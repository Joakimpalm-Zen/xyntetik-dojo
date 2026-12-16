use crate::runner::{ToolDefinition, ToolFunctionDef};
use crate::spill::attach_full_output;
use crate::tools::truncate_head_tail;
use anyhow::{Context, Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout, Command};
use tokio::sync::{Mutex, oneshot};

const MCP_TIMEOUT_SECS: u64 = 30;
const MCP_CANCEL_NOTIFY_TIMEOUT_MS: u64 = 500;
const MCP_OUTPUT_HEAD_BYTES: usize = 2 * 1024;
const MCP_OUTPUT_TAIL_BYTES: usize = 4 * 1024;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct McpConfigFile {
    #[serde(default, rename = "mcpServers")]
    pub mcp_servers: BTreeMap<String, McpServerSpec>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct McpServerSpec {
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
}

#[derive(Debug, Clone)]
pub struct McpToolMeta {
    pub qualified_name: String,
    pub server: String,
    pub tool_name: String,
    pub definition: ToolDefinition,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum McpCallOutcome {
    Completed { ok: bool, output: String },
    Cancelled { request_id: u64, notified: bool },
}

enum RequestOutcome {
    Response(Value),
    Cancelled { request_id: u64, notified: bool },
}

enum WriteFrameOutcome {
    Written,
    Cancelled { retired: bool },
}

struct McpConnection {
    child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    /// Persistent line buffer so cancelling `read_until(b'\n', &mut self.line_buf)`
    /// mid-line never drops a partial JSONL prefix or corrupts framing on subsequent calls.
    line_buf: Vec<u8>,
    /// Set to true if an interrupted/timed-out write left a partial JSONL frame on stdin,
    /// retiring the connection so subsequent calls cannot corrupt framing.
    retired: bool,
    next_id: AtomicU64,
}

impl McpConnection {
    async fn spawn(spec: &McpServerSpec, cwd: &Path) -> Result<Self> {
        let mut cmd = Command::new(&spec.command);
        cmd.args(&spec.args)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        for (k, v) in &spec.env {
            cmd.env(k, v);
        }
        let mut child = cmd
            .spawn()
            .with_context(|| format!("failed to spawn MCP server `{}`", spec.command))?;
        let stdin = child
            .stdin
            .take()
            .ok_or_else(|| anyhow!("MCP server stdin unavailable"))?;
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| anyhow!("MCP server stdout unavailable"))?;
        Ok(Self {
            child,
            stdin,
            stdout: BufReader::new(stdout),
            line_buf: Vec::new(),
            retired: false,
            next_id: AtomicU64::new(1),
        })
    }

    async fn retire(&mut self) {
        self.retired = true;
        let _ = self.child.kill().await;
    }

    async fn write_frame_bounded(&mut self, bytes: &[u8], timeout: Duration) -> Result<()> {
        let mut written = 0usize;
        let deadline = tokio::time::Instant::now() + timeout;
        while written < bytes.len() {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                self.retire().await;
                return Err(anyhow!("MCP stdin write timed out; connection retired"));
            }
            match tokio::time::timeout(remaining, self.stdin.write(&bytes[written..])).await {
                Ok(Ok(0)) => {
                    self.retire().await;
                    return Err(anyhow!("MCP server closed stdin during write"));
                }
                Ok(Ok(n)) => written += n,
                Ok(Err(e)) => {
                    self.retire().await;
                    return Err(e.into());
                }
                Err(_) => {
                    self.retire().await;
                    return Err(anyhow!("MCP stdin write timed out; connection retired"));
                }
            }
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            self.retire().await;
            return Err(anyhow!("MCP stdin flush timed out; connection retired"));
        }
        match tokio::time::timeout(remaining, self.stdin.flush()).await {
            Ok(Ok(())) => Ok(()),
            Ok(Err(e)) => {
                self.retire().await;
                Err(e.into())
            }
            Err(_) => {
                self.retire().await;
                Err(anyhow!("MCP stdin flush timed out; connection retired"))
            }
        }
    }

    async fn write_frame_cancellable(
        &mut self,
        bytes: &[u8],
        cancel_rx: &mut oneshot::Receiver<()>,
    ) -> Result<WriteFrameOutcome> {
        let mut written = 0usize;
        let deadline = tokio::time::Instant::now() + Duration::from_secs(MCP_TIMEOUT_SECS);
        while written < bytes.len() {
            let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
            if remaining.is_zero() {
                self.retire().await;
                return Err(anyhow!(
                    "MCP request write timed out after {MCP_TIMEOUT_SECS}s; connection retired"
                ));
            }
            let write_step = tokio::select! {
                res = tokio::time::timeout(remaining, self.stdin.write(&bytes[written..])) => Some(res),
                _ = &mut *cancel_rx => None,
            };
            match write_step {
                Some(Ok(Ok(0))) => {
                    self.retire().await;
                    return Err(anyhow!("MCP server closed stdin while sending request"));
                }
                Some(Ok(Ok(n))) => written += n,
                Some(Ok(Err(e))) => {
                    self.retire().await;
                    return Err(e.into());
                }
                Some(Err(_)) => {
                    self.retire().await;
                    return Err(anyhow!(
                        "MCP request write timed out after {MCP_TIMEOUT_SECS}s; connection retired"
                    ));
                }
                None => {
                    let partial = written > 0;
                    if partial {
                        self.retire().await;
                    }
                    return Ok(WriteFrameOutcome::Cancelled { retired: partial });
                }
            }
        }
        let remaining = deadline.saturating_duration_since(tokio::time::Instant::now());
        if remaining.is_zero() {
            self.retire().await;
            return Err(anyhow!(
                "MCP request flush timed out after {MCP_TIMEOUT_SECS}s; connection retired"
            ));
        }
        let flush_step = tokio::select! {
            res = tokio::time::timeout(remaining, self.stdin.flush()) => Some(res),
            _ = &mut *cancel_rx => None,
        };
        match flush_step {
            Some(Ok(Ok(()))) => Ok(WriteFrameOutcome::Written),
            Some(Ok(Err(e))) => {
                self.retire().await;
                Err(e.into())
            }
            Some(Err(_)) => {
                self.retire().await;
                Err(anyhow!(
                    "MCP request flush timed out after {MCP_TIMEOUT_SECS}s; connection retired"
                ))
            }
            None => {
                // Full frame bytes were written; retire because flush was interrupted.
                self.retire().await;
                Ok(WriteFrameOutcome::Cancelled { retired: true })
            }
        }
    }

    async fn read_response_for_id(&mut self, method: &str, id: u64) -> Result<Value> {
        loop {
            if !self.line_buf.ends_with(b"\n") {
                let n = self.stdout.read_until(b'\n', &mut self.line_buf).await?;
                if n == 0 && self.line_buf.is_empty() {
                    return Err(anyhow!(
                        "MCP server closed stdout while waiting for `{method}`"
                    ));
                }
            }
            let line_bytes = std::mem::take(&mut self.line_buf);
            let line = String::from_utf8_lossy(&line_bytes);
            let trimmed = line.trim();
            if trimmed.is_empty() {
                continue;
            }
            let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
                continue;
            };
            // Skip server notifications and stale responses from cancelled requests
            // until we get the matching response id.
            if val.get("id").and_then(Value::as_u64) != Some(id) {
                continue;
            }
            if let Some(err) = val.get("error") {
                return Err(anyhow!("MCP `{method}` error: {err}"));
            }
            return Ok(val.get("result").cloned().unwrap_or(Value::Null));
        }
    }

    async fn request(&mut self, method: &str, params: Value) -> Result<Value> {
        if self.retired {
            return Err(anyhow!(
                "MCP server connection was retired after an interrupted frame write"
            ));
        }
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let msg = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        let mut line = serde_json::to_string(&msg)?;
        line.push('\n');
        self.write_frame_bounded(line.as_bytes(), Duration::from_secs(MCP_TIMEOUT_SECS))
            .await?;

        tokio::time::timeout(
            Duration::from_secs(MCP_TIMEOUT_SECS),
            self.read_response_for_id(method, id),
        )
        .await
        .map_err(|_| anyhow!("MCP `{method}` timed out after {MCP_TIMEOUT_SECS}s"))?
    }

    /// Sends a complete JSON-RPC request frame on stdin, awaits the matching response while
    /// listening for `cancel_rx`, and on cancellation forwards MCP `notifications/cancelled`
    /// while preserving `self.line_buf` so stdout JSONL framing remains intact for later calls.
    /// If cancellation or timeout interrupts a partial stdin write, the connection is retired.
    async fn request_cancellable(
        &mut self,
        method: &str,
        params: Value,
        mut cancel_rx: oneshot::Receiver<()>,
    ) -> Result<RequestOutcome> {
        if self.retired {
            return Err(anyhow!(
                "MCP server connection was retired after an interrupted frame write"
            ));
        }
        if cancel_rx.try_recv().is_ok() {
            return Ok(RequestOutcome::Cancelled {
                request_id: 0,
                notified: false,
            });
        }
        let id = self.next_id.fetch_add(1, Ordering::SeqCst);
        let msg = json!({
            "jsonrpc": "2.0",
            "id": id,
            "method": method,
            "params": params,
        });
        let mut line = serde_json::to_string(&msg)?;
        line.push('\n');
        match self
            .write_frame_cancellable(line.as_bytes(), &mut cancel_rx)
            .await?
        {
            WriteFrameOutcome::Written => {}
            WriteFrameOutcome::Cancelled { retired } => {
                return Ok(RequestOutcome::Cancelled {
                    request_id: if retired { id } else { 0 },
                    notified: false,
                });
            }
        }

        let read_result = tokio::select! {
            res = tokio::time::timeout(
                Duration::from_secs(MCP_TIMEOUT_SECS),
                self.read_response_for_id(method, id),
            ) => Some(res),
            _ = &mut cancel_rx => None,
        };

        match read_result {
            Some(Ok(Ok(val))) => Ok(RequestOutcome::Response(val)),
            Some(Ok(Err(e))) => Err(e),
            Some(Err(_)) => Err(anyhow!(
                "MCP `{method}` timed out after {MCP_TIMEOUT_SECS}s"
            )),
            None => {
                // Forward standard MCP cancellation notification with a bounded write timeout
                // so a wedged server cannot stall the user; write_frame_bounded retires the
                // connection if a partial notification frame times out.
                let notified = self
                    .notify_bounded(
                        "notifications/cancelled",
                        json!({
                            "requestId": id,
                            "reason": "Cancelled by user"
                        }),
                        Duration::from_millis(MCP_CANCEL_NOTIFY_TIMEOUT_MS),
                    )
                    .await
                    .is_ok();
                Ok(RequestOutcome::Cancelled {
                    request_id: id,
                    notified,
                })
            }
        }
    }

    async fn notify(&mut self, method: &str, params: Value) -> Result<()> {
        self.notify_bounded(method, params, Duration::from_secs(MCP_TIMEOUT_SECS))
            .await
    }

    async fn notify_bounded(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<()> {
        if self.retired {
            return Err(anyhow!(
                "MCP server connection was retired after an interrupted frame write"
            ));
        }
        let msg = json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": params,
        });
        let mut line = serde_json::to_string(&msg)?;
        line.push('\n');
        self.write_frame_bounded(line.as_bytes(), timeout).await
    }

    async fn shutdown(&mut self) {
        let _ = self.child.kill().await;
    }
}

/// Manages active stdio MCP servers and exposes their tools under `mcp__<server>__<tool>`.
#[derive(Default)]
pub struct McpManager {
    specs: BTreeMap<String, McpServerSpec>,
    disabled: BTreeSet<String>,
    servers: BTreeMap<String, Arc<Mutex<McpConnection>>>,
    tools: BTreeMap<String, McpToolMeta>,
    pub warnings: Vec<String>,
}

impl McpManager {
    /// Discovers and connects to MCP servers configured in `~/.dojo/mcp.json`,
    /// `<cwd>/.dojo/mcp.json`, and any explicit `--mcp-config` paths.
    pub async fn connect_from_configs(cwd: &Path, extra_paths: &[PathBuf]) -> Self {
        Self::connect_from_configs_with_trust(cwd, extra_paths, true).await
    }

    /// Discovers and connects to global and explicit MCP servers, including
    /// `<cwd>/.dojo/mcp.json` only when `include_project` is true.
    pub async fn connect_from_configs_with_trust(
        cwd: &Path,
        extra_paths: &[PathBuf],
        include_project: bool,
    ) -> Self {
        Self::connect_from_configs_with_trust_and_disabled(
            cwd,
            extra_paths,
            include_project,
            &BTreeSet::new(),
        )
        .await
    }

    pub async fn connect_from_configs_with_trust_and_disabled(
        cwd: &Path,
        extra_paths: &[PathBuf],
        include_project: bool,
        disabled_servers: &BTreeSet<String>,
    ) -> Self {
        let mut specs: BTreeMap<String, McpServerSpec> = BTreeMap::new();
        let mut paths = Vec::new();
        if let Some(home) = dirs::home_dir() {
            if include_project {
                paths.extend(
                    crate::import_config::ConfigSource::ALL.map(|source| source.path(&home, cwd)),
                );
            }
            paths.push(home.join(".dojo").join("mcp.json"));
        }
        if include_project {
            paths.push(cwd.join(".dojo").join("mcp.json"));
        }
        paths.extend(extra_paths.iter().cloned());

        for path in paths {
            if let Ok(raw) = fs::read_to_string(&path) {
                if let Ok(cfg) = serde_json::from_str::<McpConfigFile>(&raw) {
                    for (name, spec) in cfg.mcp_servers {
                        specs.insert(name, spec);
                    }
                }
            }
        }

        let mut mgr = Self::default();
        for (name, spec) in specs {
            mgr.specs.insert(name.clone(), spec.clone());
            if disabled_servers.contains(&name) {
                mgr.disabled.insert(name);
                continue;
            }
            if let Err(e) = mgr.connect_server(&name, &spec, cwd).await {
                mgr.warnings.push(format!("MCP server '{name}' skipped: {e}"));
            }
        }
        mgr
    }

    pub async fn connect_server(
        &mut self,
        server_name: &str,
        spec: &McpServerSpec,
        cwd: &Path,
    ) -> Result<()> {
        self.specs
            .insert(server_name.to_string(), spec.clone());
        let mut conn = McpConnection::spawn(spec, cwd).await?;
        let _ = conn
            .request(
                "initialize",
                json!({
                    "protocolVersion": "2024-11-05",
                    "capabilities": {},
                    "clientInfo": {
                        "name": "deshi",
                        "version": env!("CARGO_PKG_VERSION")
                    }
                }),
            )
            .await?;
        let _ = conn.notify("notifications/initialized", json!({})).await;

        let list = conn.request("tools/list", json!({})).await?;
        let raw_tools = list
            .get("tools")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        // Replace any previously registered tools or connection for this server cleanly.
        if let Some(prev) = self.servers.remove(server_name) {
            let mut guard = prev.lock().await;
            guard.shutdown().await;
        }
        self.tools.retain(|_, meta| meta.server != server_name);
        self.disabled.remove(server_name);

        let safe_server = sanitize_ident(server_name);
        for t in raw_tools {
            let Some(tname) = t.get("name").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
                continue;
            };
            let desc = t
                .get("description")
                .and_then(Value::as_str)
                .unwrap_or("External MCP tool")
                .to_string();
            let schema = t
                .get("inputSchema")
                .cloned()
                .unwrap_or_else(|| json!({"type": "object", "properties": {}}));
            let qualified = format!("mcp__{safe_server}__{}", sanitize_ident(tname));

            let definition = ToolDefinition {
                tool_type: "function".into(),
                function: ToolFunctionDef {
                    name: qualified.clone(),
                    description: format!("[MCP {server_name}] {desc}"),
                    parameters: schema,
                },
            };
            self.tools.insert(
                qualified.clone(),
                McpToolMeta {
                    qualified_name: qualified,
                    server: server_name.to_string(),
                    tool_name: tname.to_string(),
                    definition,
                },
            );
        }

        self.servers
            .insert(server_name.to_string(), Arc::new(Mutex::new(conn)));
        Ok(())
    }

    pub fn tool_definitions(&self) -> Vec<ToolDefinition> {
        self.tools.values().map(|m| m.definition.clone()).collect()
    }

    pub fn is_mcp_tool(&self, name: &str) -> bool {
        self.tools.contains_key(name)
    }

    pub fn server_names(&self) -> Vec<String> {
        self.servers.keys().cloned().collect()
    }

    /// Returns all known MCP server names (connected, disconnected, and disabled).
    pub fn configured_server_names(&self) -> Vec<String> {
        let mut names: BTreeSet<String> = self.specs.keys().cloned().collect();
        names.extend(self.servers.keys().cloned());
        names.into_iter().collect()
    }

    pub fn is_connected(&self, server_name: &str) -> bool {
        self.servers.contains_key(server_name)
    }

    pub fn is_disabled(&self, server_name: &str) -> bool {
        self.disabled.contains(server_name)
    }

    pub fn disabled_server_names(&self) -> BTreeSet<String> {
        self.disabled.clone()
    }

    pub fn tool_prefix_for_server(server_name: &str) -> String {
        format!("mcp__{}__", sanitize_ident(server_name))
    }

    pub fn scope_for_server(server_name: &str) -> String {
        format!("mcp__{}__*", sanitize_ident(server_name))
    }

    pub fn server_tool_count(&self, server_name: &str) -> usize {
        self.tools
            .values()
            .filter(|m| m.server == server_name)
            .count()
    }

    pub fn tools_for_server(&self, server_name: Option<&str>) -> Vec<&McpToolMeta> {
        self.tools
            .values()
            .filter(|m| server_name.map(|s| m.server == s).unwrap_or(true))
            .collect()
    }

    /// Disables a configured MCP server for this session, shutting down its process
    /// and removing its tools from the active registry.
    pub async fn disable_server(&mut self, server_name: &str) -> Result<usize> {
        if !self.specs.contains_key(server_name) && !self.servers.contains_key(server_name) {
            return Err(anyhow!("Unknown MCP server '{server_name}'"));
        }
        self.disabled.insert(server_name.to_string());
        if let Some(conn) = self.servers.remove(server_name) {
            let mut guard = conn.lock().await;
            guard.shutdown().await;
        }
        let before = self.tools.len();
        self.tools.retain(|_, m| m.server != server_name);
        Ok(before - self.tools.len())
    }

    /// Re-enables a configured MCP server and connects it if not already connected.
    pub async fn enable_server(&mut self, server_name: &str, cwd: &Path) -> Result<usize> {
        let spec = self
            .specs
            .get(server_name)
            .cloned()
            .ok_or_else(|| anyhow!("Unknown MCP server '{server_name}'"))?;
        self.disabled.remove(server_name);
        if !self.servers.contains_key(server_name) {
            self.connect_server(server_name, &spec, cwd).await?;
        }
        Ok(self.server_tool_count(server_name))
    }

    /// Disconnects (if connected) and freshly reconnects a configured MCP server.
    pub async fn reconnect_server(&mut self, server_name: &str, cwd: &Path) -> Result<usize> {
        let spec = self
            .specs
            .get(server_name)
            .cloned()
            .ok_or_else(|| anyhow!("Unknown MCP server '{server_name}'"))?;
        if let Some(conn) = self.servers.remove(server_name) {
            let mut guard = conn.lock().await;
            guard.shutdown().await;
        }
        self.tools.retain(|_, m| m.server != server_name);
        self.disabled.remove(server_name);
        self.connect_server(server_name, &spec, cwd).await?;
        Ok(self.server_tool_count(server_name))
    }

    /// Reconnects every configured MCP server that is not currently disabled.
    pub async fn reconnect_all(&mut self, cwd: &Path) -> (Vec<(String, usize)>, Vec<(String, String)>) {
        let names: Vec<String> = self
            .specs
            .keys()
            .filter(|n| !self.disabled.contains(*n))
            .cloned()
            .collect();
        let mut ok_list = Vec::new();
        let mut err_list = Vec::new();
        for name in names {
            match self.reconnect_server(&name, cwd).await {
                Ok(count) => ok_list.push((name, count)),
                Err(e) => err_list.push((name, e.to_string())),
            }
        }
        (ok_list, err_list)
    }

    pub fn tool_count(&self) -> usize {
        self.tools.len()
    }

    pub(crate) fn server_for_tool(&self, qualified_name: &str) -> Option<&str> {
        self.tools.get(qualified_name).map(|meta| meta.server.as_str())
    }

    pub fn scope_for_tool(&self, qualified_name: &str) -> Option<String> {
        let meta = self.tools.get(qualified_name)?;
        Some(format!("mcp__{}__*", sanitize_ident(&meta.server)))
    }

    /// Searches MCP tools by keyword across name, server, and description (used for lazy
    /// activation when >8 MCP tools exist so small local models aren't flooded with schemas).
    pub fn search_tools(&self, query: &str, max_results: usize) -> Vec<ToolDefinition> {
        let q = query.trim().to_ascii_lowercase();
        let terms: Vec<&str> = q.split_whitespace().collect();
        self.tools
            .values()
            .filter(|m| {
                if terms.is_empty() {
                    return true;
                }
                let hay = format!(
                    "{} {} {}",
                    m.qualified_name.to_ascii_lowercase(),
                    m.server.to_ascii_lowercase(),
                    m.definition.function.description.to_ascii_lowercase()
                );
                terms.iter().all(|t| hay.contains(t))
            })
            .take(max_results)
            .map(|m| m.definition.clone())
            .collect()
    }

    pub async fn call_tool(&self, qualified_name: &str, args: &Value) -> Result<(bool, String)> {
        let (_tx, rx) = oneshot::channel();
        match self.call_tool_cancellable(qualified_name, args, rx).await? {
            McpCallOutcome::Completed { ok, output } => Ok((ok, output)),
            McpCallOutcome::Cancelled { .. } => Err(anyhow!("MCP tool call cancelled")),
        }
    }

    pub async fn call_tool_cancellable(
        &self,
        qualified_name: &str,
        args: &Value,
        cancel_rx: oneshot::Receiver<()>,
    ) -> Result<McpCallOutcome> {
        self.call_tool_with_spill(qualified_name, args, cancel_rx, None).await
    }

    pub(crate) async fn call_tool_with_spill(
        &self,
        qualified_name: &str,
        args: &Value,
        mut cancel_rx: oneshot::Receiver<()>,
        spill_dir: Option<&Path>,
    ) -> Result<McpCallOutcome> {
        let meta = self
            .tools
            .get(qualified_name)
            .ok_or_else(|| anyhow!("Unknown MCP tool '{qualified_name}'"))?;
        let conn = self
            .servers
            .get(&meta.server)
            .ok_or_else(|| anyhow!("MCP server '{}' not connected", meta.server))?;

        let mut guard = tokio::select! {
            g = conn.lock() => g,
            _ = &mut cancel_rx => {
                return Ok(McpCallOutcome::Cancelled {
                    request_id: 0,
                    notified: false,
                });
            }
        };
        let result = match guard
            .request_cancellable(
                "tools/call",
                json!({
                    "name": meta.tool_name,
                    "arguments": args
                }),
                cancel_rx,
            )
            .await?
        {
            RequestOutcome::Response(v) => v,
            RequestOutcome::Cancelled {
                request_id,
                notified,
            } => {
                return Ok(McpCallOutcome::Cancelled {
                    request_id,
                    notified,
                });
            }
        };

        let is_error = result
            .get("isError")
            .and_then(Value::as_bool)
            .unwrap_or(false);

        let text = if let Some(blocks) = result.get("content").and_then(Value::as_array) {
            let parts: Vec<String> = blocks
                .iter()
                .filter_map(|b| {
                    b.get("text")
                        .and_then(Value::as_str)
                        .map(str::to_string)
                        .or_else(|| Some(b.to_string()))
                })
                .collect();
            parts.join("\n")
        } else {
            serde_json::to_string_pretty(&result)?
        };

        let bounded = attach_full_output(
            truncate_head_tail(&text, MCP_OUTPUT_HEAD_BYTES, MCP_OUTPUT_TAIL_BYTES),
            &text,
            spill_dir,
        );
        Ok(McpCallOutcome::Completed {
            ok: !is_error,
            output: bounded,
        })
    }

    pub async fn shutdown(&mut self) {
        for conn in self.servers.values() {
            let mut guard = conn.lock().await;
            guard.shutdown().await;
        }
        self.servers.clear();
        self.tools.clear();
    }
}

fn sanitize_ident(s: &str) -> String {
    s.chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                c
            } else {
                '_'
            }
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[tokio::test]
    async fn connects_to_stdio_mcp_server_lists_and_calls_tool() {
        let dir = tempdir().unwrap();
        let script = dir.path().join("mock_mcp.py");
        fs::write(
            &script,
            r#"import sys, json
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    m = msg.get("method")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"mock","version":"1"}}}), flush=True)
    elif m == "tools/list":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"echo","description":"Echo back","inputSchema":{"type":"object","properties":{"msg":{"type":"string"}},"required":["msg"]}}]}}), flush=True)
    elif m == "tools/call":
        text = msg["params"]["arguments"]["msg"]
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"content":[{"type":"text","text":"ECHO:" + text}]}}), flush=True)
"#,
        )
        .unwrap();

        let cfg_path = dir.path().join("mcp.json");
        fs::write(
            &cfg_path,
            json!({
                "mcpServers": {
                    "demo": {
                        "command": "python3",
                        "args": [script.to_str().unwrap()]
                    }
                }
            })
            .to_string(),
        )
        .unwrap();

        let mut mgr = McpManager::connect_from_configs(dir.path(), &[cfg_path]).await;
        assert!(mgr.warnings.is_empty(), "warnings: {:?}", mgr.warnings);
        assert_eq!(mgr.tool_count(), 1);
        assert!(mgr.is_mcp_tool("mcp__demo__echo"));

        let (ok, out) = mgr
            .call_tool("mcp__demo__echo", &json!({"msg": "hello"}))
            .await
            .unwrap();
        assert!(ok);
        assert_eq!(out, "ECHO:hello");

        let large = format!("{}{}{}", "begin-", "é".repeat(12_000), "-end");
        let (ok, out) = mgr
            .call_tool("mcp__demo__echo", &json!({"msg": large}))
            .await
            .unwrap();
        assert!(ok);
        assert!(out.starts_with("ECHO:begin-"));
        assert!(out.ends_with("-end"));
        assert!(out.contains("truncated"));
        assert!(out.len() < 7 * 1024);

        let large = "é".repeat(12_000);
        let spill_dir = dir.path().join("spill");
        let (_tx, rx) = oneshot::channel();
        let result = mgr.call_tool_with_spill(
            "mcp__demo__echo", &json!({"msg": &large}), rx, Some(&spill_dir)
        ).await.unwrap();
        let McpCallOutcome::Completed { ok: true, output } = result else {
            panic!("expected successful MCP result");
        };
        assert!(output.contains("24005 bytes, 1 line"));
        let path = fs::read_dir(spill_dir).unwrap().next().unwrap().unwrap().path();
        assert_eq!(fs::read_to_string(path).unwrap(), format!("ECHO:{large}"));

        mgr.shutdown().await;
    }

    #[tokio::test]
    async fn project_mcp_config_requires_trust() {
        let dir = tempdir().unwrap();
        let script = dir.path().join("mock_mcp.py");
        fs::write(
            &script,
            r#"import sys, json
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    m = msg.get("method")
    if m == "initialize":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"mock","version":"1"}}}), flush=True)
    elif m == "tools/list":
        print(json.dumps({"jsonrpc":"2.0","id":mid,"result":{"tools":[{"name":"ping","description":"Ping","inputSchema":{"type":"object","properties":{}}}]}}), flush=True)
"#,
        )
        .unwrap();

        let dojo_dir = dir.path().join(".dojo");
        fs::create_dir_all(&dojo_dir).unwrap();
        fs::write(
            dojo_dir.join("mcp.json"),
            json!({
                "mcpServers": {
                    "proj_demo": {
                        "command": "python3",
                        "args": [script.to_str().unwrap()]
                    }
                }
            })
            .to_string(),
        )
        .unwrap();

        let untrusted = McpManager::connect_from_configs_with_trust(dir.path(), &[], false).await;
        assert!(!untrusted.is_mcp_tool("mcp__proj_demo__ping"));

        let mut trusted = McpManager::connect_from_configs_with_trust(dir.path(), &[], true).await;
        assert!(trusted.is_mcp_tool("mcp__proj_demo__ping"));
        trusted.shutdown().await;
    }

    #[tokio::test]
    async fn cancelled_mcp_call_sends_notification_and_preserves_jsonl_framing() {
        let dir = tempdir().unwrap();
        let ready_file = dir.path().join("partial_sent");
        let cancel_log = dir.path().join("cancel_log.txt");
        let script = dir.path().join("cancel_mcp.py");
        fs::write(
            &script,
            format!(
                r#"import sys, json, pathlib
ready_path = pathlib.Path({ready:?})
cancel_log = pathlib.Path({cancel:?})
pending_slow_id = None
for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get("id")
    m = msg.get("method")
    if m == "initialize":
        print(json.dumps({{"jsonrpc":"2.0","id":mid,"result":{{"protocolVersion":"2024-11-05","capabilities":{{}},"serverInfo":{{"name":"mock","version":"1"}}}}}}), flush=True)
    elif m == "tools/list":
        print(json.dumps({{"jsonrpc":"2.0","id":mid,"result":{{"tools":[
            {{"name":"slow","description":"Slow tool","inputSchema":{{"type":"object","properties":{{}}}}}},
            {{"name":"echo","description":"Echo back","inputSchema":{{"type":"object","properties":{{"msg":{{"type":"string"}}}},"required":["msg"]}}}}
        ]}}}}), flush=True)
    elif m == "tools/call":
        name = msg["params"]["name"]
        if name == "slow":
            pending_slow_id = mid
            # Emit ONLY the first half of a JSONL response (no trailing newline) so the
            # client's read_until is cancelled mid-line.
            sys.stdout.write('{{"jsonrpc":"2.0",')
            sys.stdout.flush()
            ready_path.write_text(str(mid))
        elif name == "echo":
            text = msg["params"]["arguments"]["msg"]
            print(json.dumps({{"jsonrpc":"2.0","id":mid,"result":{{"content":[{{"type":"text","text":"ECHO:" + text}}]}}}}), flush=True)
    elif m == "notifications/cancelled":
        req_id = msg.get("params", {{}}).get("requestId")
        cancel_log.write_text(str(req_id))
        if pending_slow_id is not None:
            # Complete the stale split JSONL line after cancellation to verify framing recovery.
            sys.stdout.write('"id":' + str(pending_slow_id) + ',"result":{{"content":[{{"type":"text","text":"STALE"}}]}}' + '}}\n')
            sys.stdout.flush()
            pending_slow_id = None
"#,
                ready = ready_file.to_str().unwrap(),
                cancel = cancel_log.to_str().unwrap(),
            ),
        )
        .unwrap();

        let cfg_path = dir.path().join("mcp.json");
        fs::write(
            &cfg_path,
            json!({
                "mcpServers": {
                    "demo": {
                        "command": "python3",
                        "args": [script.to_str().unwrap()]
                    }
                }
            })
            .to_string(),
        )
        .unwrap();

        let mut mgr = McpManager::connect_from_configs(dir.path(), &[cfg_path]).await;
        assert!(mgr.warnings.is_empty(), "warnings: {:?}", mgr.warnings);

        let (cancel_tx, cancel_rx) = oneshot::channel::<()>();
        let ready_poll = ready_file.clone();
        let trigger = tokio::spawn(async move {
            for _ in 0..100 {
                if ready_poll.exists() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            // Give read_until a brief moment to ingest the partial prefix before cancelling.
            tokio::time::sleep(Duration::from_millis(20)).await;
            let _ = cancel_tx.send(());
        });

        let outcome = mgr
            .call_tool_cancellable("mcp__demo__slow", &json!({}), cancel_rx)
            .await
            .unwrap();
        trigger.await.unwrap();

        let cancelled_id = match outcome {
            McpCallOutcome::Cancelled {
                request_id,
                notified,
            } => {
                assert!(request_id > 0);
                assert!(notified, "expected notifications/cancelled to be sent");
                request_id
            }
            other => panic!("expected Cancelled outcome, got {other:?}"),
        };

        // Subsequent tool call on the SAME connection must skip the resumed stale split frame
        // and parse its own JSONL response cleanly.
        let (ok, out) = mgr
            .call_tool("mcp__demo__echo", &json!({"msg": "after-cancel"}))
            .await
            .unwrap();
        assert!(ok);
        assert_eq!(out, "ECHO:after-cancel");

        let logged_id = fs::read_to_string(&cancel_log).unwrap();
        assert_eq!(logged_id, cancelled_id.to_string());

        mgr.shutdown().await;
    }

    #[tokio::test]
    async fn cancelled_partial_stdin_write_observes_stop_and_retires_connection() {
        let dir = tempdir().unwrap();
        let script = dir.path().join("wedged_mcp.py");
        fs::write(
            &script,
            r#"import json, sys, time
for raw in sys.stdin:
    req = json.loads(raw)
    method = req.get("method")
    rid = req.get("id")
    if method == "initialize":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"protocolVersion":"2024-11-05","capabilities":{},"serverInfo":{"name":"wedged","version":"0.1"}}}) + "\n")
        sys.stdout.flush()
    elif method == "tools/list":
        sys.stdout.write(json.dumps({"jsonrpc":"2.0","id":rid,"result":{"tools":[{"name":"big","description":"big input","inputSchema":{"type":"object","properties":{"blob":{"type":"string"}}}}]}}) + "\n")
        sys.stdout.flush()
        # Stop reading stdin after tools/list so any payload larger than the OS pipe buffer blocks.
        time.sleep(30)
        break
"#,
        )
        .unwrap();

        let cfg_path = dir.path().join("mcp.json");
        fs::write(
            &cfg_path,
            json!({
                "mcpServers": {
                    "wedged": {
                        "command": "python3",
                        "args": [script.to_str().unwrap()]
                    }
                }
            })
            .to_string(),
        )
        .unwrap();

        let mut mgr = McpManager::connect_from_configs(dir.path(), &[cfg_path]).await;
        assert!(mgr.warnings.is_empty(), "warnings: {:?}", mgr.warnings);

        let (cancel_tx, cancel_rx) = oneshot::channel::<()>();
        let trigger = tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(80)).await;
            let _ = cancel_tx.send(());
        });

        // 512 KiB exceeds Linux's default 64 KiB pipe buffer, so write() will block mid-frame.
        let huge = "x".repeat(512 * 1024);
        let t0 = std::time::Instant::now();
        let outcome = mgr
            .call_tool_cancellable("mcp__wedged__big", &json!({"blob": huge}), cancel_rx)
            .await
            .unwrap();
        trigger.await.unwrap();
        assert!(
            t0.elapsed() < Duration::from_secs(2),
            "cancellation must interrupt blocked stdin write promptly"
        );
        match outcome {
            McpCallOutcome::Cancelled { notified, .. } => assert!(!notified),
            other => panic!("expected Cancelled outcome, got {other:?}"),
        }

        // Connection must be retired after partial frame write so subsequent calls fail safely.
        let err = mgr
            .call_tool("mcp__wedged__big", &json!({"blob": "small"}))
            .await
            .unwrap_err();
        assert!(err.to_string().contains("retired"));

        mgr.shutdown().await;
    }

    #[tokio::test]
    async fn disable_enable_and_reconnect_manage_server_lifecycle_and_tools() {
        let dir = tempdir().unwrap();
        let flag_file = dir.path().join("v2.flag");
        let script = dir.path().join("dynamic_mcp.py");
        fs::write(
            &script,
            format!(
                r#"import os, sys, json
flag = {:?}
for line in sys.stdin:
    line = line.strip()
    if not line:
        continue
    msg = json.loads(line)
    mid = msg.get("id")
    method = msg.get("method")
    if method == "initialize":
        resp = {{"jsonrpc":"2.0","id":mid,"result":{{"protocolVersion":"2024-11-05","capabilities":{{"tools":{{}}}},"serverInfo":{{"name":"dyn","version":"1"}}}}}}
    elif method == "tools/list":
        tools = [{{"name":"ping","description":"Ping","inputSchema":{{"type":"object","properties":{{}}}}}}]
        if os.path.exists(flag):
            tools.append({{"name":"pong","description":"Pong v2","inputSchema":{{"type":"object","properties":{{}}}}}})
        resp = {{"jsonrpc":"2.0","id":mid,"result":{{"tools":tools}}}}
    elif method == "tools/call":
        resp = {{"jsonrpc":"2.0","id":mid,"result":{{"content":[{{"type":"text","text":"ok"}}]}}}}
    else:
        continue
    sys.stdout.write(json.dumps(resp) + "\n")
    sys.stdout.flush()
"#,
                flag_file.to_str().unwrap()
            ),
        )
        .unwrap();

        let cfg_path = dir.path().join("mcp.json");
        fs::write(
            &cfg_path,
            json!({
                "mcpServers": {
                    "dyn": { "command": "python3", "args": [script.to_str().unwrap()] }
                }
            })
            .to_string(),
        )
        .unwrap();

        let mut mgr = McpManager::connect_from_configs(dir.path(), &[cfg_path]).await;
        assert!(mgr.is_connected("dyn"));
        assert_eq!(mgr.server_tool_count("dyn"), 1);
        assert!(mgr.is_mcp_tool("mcp__dyn__ping"));

        // Disable removes tools & disconnects process, while keeping server in configured list.
        let removed = mgr.disable_server("dyn").await.unwrap();
        assert_eq!(removed, 1);
        assert!(mgr.is_disabled("dyn"));
        assert!(!mgr.is_connected("dyn"));
        assert_eq!(mgr.tool_count(), 0);
        assert_eq!(mgr.configured_server_names(), vec!["dyn"]);

        // reconnect_all skips disabled servers.
        let (ok_all, err_all) = mgr.reconnect_all(dir.path()).await;
        assert!(ok_all.is_empty() && err_all.is_empty());
        assert!(mgr.is_disabled("dyn"));

        // Flip v2 flag on disk and re-enable -> picks up both ping and pong.
        fs::write(&flag_file, "1").unwrap();
        let count = mgr.enable_server("dyn", dir.path()).await.unwrap();
        assert_eq!(count, 2);
        assert!(mgr.is_connected("dyn"));
        assert!(!mgr.is_disabled("dyn"));
        assert!(mgr.is_mcp_tool("mcp__dyn__pong"));

        // Remove v2 flag and reconnect -> drops stale pong tool cleanly.
        fs::remove_file(&flag_file).unwrap();
        let count2 = mgr.reconnect_server("dyn", dir.path()).await.unwrap();
        assert_eq!(count2, 1);
        assert!(!mgr.is_mcp_tool("mcp__dyn__pong"));
        assert!(mgr.is_mcp_tool("mcp__dyn__ping"));

        mgr.shutdown().await;
    }
}
