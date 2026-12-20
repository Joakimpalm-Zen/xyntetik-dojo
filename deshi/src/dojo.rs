use crate::config::PermissionMode;
use crate::decide::AnsweredBy;
use crate::events::ToolStatus;
use crate::tasks::TaskItem;
use crate::turn_report::{MAX_TURN_REPORT_BYTES, OpenTurn, TurnEnd};
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
use std::path::{Component, Path, PathBuf};
use std::sync::{
    Arc, Mutex,
    atomic::{AtomicU64, Ordering},
};
use std::time::Duration;
use tokio::sync::{mpsc, oneshot};

struct QueuedHook {
    body: Value,
    ack: Option<oneshot::Sender<bool>>,
}

/// The version of the hook metadata below, sent as `v` on every hook. Fields are only ever added: a Dojo that does
/// not know one ignores it. The schema and its fixtures are in `Tests/contract/deshi-hooks`.
pub const HOOK_SCHEMA: u64 = 1;
/// Most paths one hook names. The rest are counted, never listed.
pub const MAX_HOOK_PATHS: usize = 20;
/// Longest path one hook names, in bytes.
pub const MAX_HOOK_PATH_BYTES: usize = 240;

/// How a run ended, as Deshi knows it. Nothing here says that a task is done: `TurnEnded` only means that the model
/// ended its turn without asking for another tool.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopKind {
    TurnEnded,
    Cancelled,
    Error,
    Blocked,
    Incomplete,
    Exit,
}

impl StopKind {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::TurnEnded => "turn_ended",
            Self::Cancelled => "cancelled",
            Self::Error => "error",
            Self::Blocked => "blocked",
            Self::Incomplete => "incomplete",
            Self::Exit => "exit",
        }
    }
}

/// What a permission prompt shows Dojo: the tool, and for a file tool the files, as safe relative paths. Never the
/// command, the arguments or any content.
#[derive(Debug, Clone, Default)]
pub struct PermissionAsk<'a> {
    pub tool: &'a str,
    pub tool_call_id: &'a str,
    pub paths: WorkspacePaths,
}

/// What a tool call came to, for `PostToolUse`. `paths` are the files it changed, for a file tool that did.
#[derive(Debug, Clone)]
pub struct ToolUse<'a> {
    pub tool_call_id: &'a str,
    pub status: ToolStatus,
    pub paths: WorkspacePaths,
}

/// Paths inside the working folder, relative to it, as a hook may name them, and how many could not be named.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct WorkspacePaths {
    pub paths: Vec<String>,
    pub omitted: usize,
}

impl WorkspacePaths {
    /// Each raw path as a tool was given it, resolved as the file tools resolve it, then named relative to `cwd`.
    /// One outside `cwd`, one that is not plain UTF-8, too long, or past the first [`MAX_HOOK_PATHS`] is counted in
    /// `omitted` instead.
    pub fn of(cwd: &Path, extra_dirs: &[PathBuf], raws: &[&str]) -> Self {
        let mut out = Self::default();
        for raw in raws {
            let resolved = crate::tools::resolve_path_in_dirs(cwd, extra_dirs, raw);
            match relative_to(cwd, &resolved) {
                Some(path) if out.paths.len() < MAX_HOOK_PATHS && !out.paths.contains(&path) => out.paths.push(path),
                Some(path) if out.paths.contains(&path) => {}
                _ => out.omitted += 1,
            }
        }
        out
    }

    fn put(&self, map: &mut serde_json::Map<String, Value>) {
        if !self.paths.is_empty() {
            map.insert("paths".into(), json!(self.paths));
        }
        if self.omitted > 0 {
            map.insert("paths_omitted".into(), json!(self.omitted));
        }
    }
}

/// `path` without `.` and with each `..` taking the name before it away, by its text alone: nothing on disk is read,
/// so a link is named as the tool named it. None for a path that climbs above its start.
fn lexical(path: &Path) -> Option<PathBuf> {
    let mut out = PathBuf::new();
    for part in path.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                if !out.pop() {
                    return None;
                }
            }
            other => out.push(other.as_os_str()),
        }
    }
    Some(out)
}

/// `path` named relative to `cwd`, when it lies inside it: plain names only, valid UTF-8 without control characters,
/// at most [`MAX_HOOK_PATH_BYTES`] bytes.
pub(crate) fn relative_to(cwd: &Path, path: &Path) -> Option<String> {
    let (cwd, path) = (lexical(cwd)?, lexical(&cwd.join(path))?);
    let inside = path.strip_prefix(&cwd).ok()?;
    if inside.as_os_str().is_empty() || !inside.components().all(|c| matches!(c, Component::Normal(_))) {
        return None;
    }
    let text = inside.to_str()?;
    (text.len() <= MAX_HOOK_PATH_BYTES && !text.chars().any(char::is_control)).then(|| text.to_string())
}

/// The model's id for a tool call, when it is a short plain token. Anything else is left out.
fn safe_call_id(id: &str) -> Option<&str> {
    let plain = id.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b':' | b'-'));
    ((1..=64).contains(&id.len()) && plain).then_some(id)
}

/// `DOJO_ASSIGNMENT` when it is a canonical lowercase UUID, as Dojo writes it.
pub fn canonical_assignment(raw: &str) -> Option<String> {
    let b = raw.as_bytes();
    let ok = b.len() == 36
        && b.iter().enumerate().all(|(i, c)| match i {
            8 | 13 | 18 | 23 => *c == b'-',
            _ => c.is_ascii_digit() || (b'a'..=b'f').contains(c),
        });
    ok.then(|| raw.to_string())
}

/// Native client for the Xyntetik Dojo loopback supervisor bus.
/// Supports both state hooks (`/hook`, delivered FIFO with monotonic `seq`)
/// and first-class peer bus operations (`/panes`, `/send`, `/read`, `/state`, `/watch`).
#[derive(Clone)]
pub struct DojoBus {
    token: Option<String>,
    base_url: String,
    client: reqwest::Client,
    hook_seq: Arc<AtomicU64>,
    hook_tx: Arc<Mutex<Option<mpsc::UnboundedSender<QueuedHook>>>>,
    /// The Bocka assignment Dojo started this pane for, from `DOJO_ASSIGNMENT`.
    assignment: Option<String>,
    /// The agent run under way: from `UserPromptSubmit` to its `Stop`.
    run: Arc<Mutex<Option<String>>>,
    /// Where run and approval ids come from: fresh UUIDs, or a test's own.
    ids: Arc<dyn Fn() -> String + Send + Sync>,
    /// Dojo bound this pane to a local Runner role, so its requests are reported (`RunnerTurn`).
    turn_reports: bool,
    /// This Deshi was started by a tool of another one: it posts no hooks, and the bus operations stay.
    child: bool,
}

impl std::fmt::Debug for DojoBus {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("DojoBus")
            .field("enabled", &self.token.is_some())
            .field("base_url", &self.base_url)
            .field("assignment", &self.assignment)
            .finish()
    }
}

impl std::fmt::Debug for QueuedHook {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("QueuedHook")
            .field("body", &self.body)
            .field("has_ack", &self.ack.is_some())
            .finish()
    }
}

impl DojoBus {
    pub fn new(token: Option<String>, port: u16) -> Self {
        let client = reqwest::Client::builder()
            .timeout(Duration::from_secs(5))
            .build()
            .unwrap_or_default();
        Self {
            token: token.filter(|t| !t.trim().is_empty()),
            base_url: format!("http://127.0.0.1:{port}"),
            client,
            hook_seq: Arc::new(AtomicU64::new(1)),
            hook_tx: Arc::new(Mutex::new(None)),
            assignment: None,
            run: Arc::new(Mutex::new(None)),
            ids: Arc::new(|| uuid::Uuid::new_v4().to_string()),
            turn_reports: false,
            child: false,
        }
    }

    /// A Deshi that a tool of another one started (`DOJO_DESHI_CHILD=1`) shares that pane's token. Its own session,
    /// runs and turns are not the pane's, so it posts no hooks at all. `dojo_send` and the other bus tools still work.
    pub fn as_tool_child(mut self, child: bool) -> Self {
        self.child = child;
        self
    }

    /// Report each model request (`RunnerTurn`) when `DOJO_RUNNER_ROLE` binds this pane to a local Runner role, as
    /// the Pi extension does. Nothing is reported otherwise.
    pub fn with_runner_role(mut self, role: Option<&str>) -> Self {
        self.turn_reports = crate::turn_report::is_local_runner_role(role);
        self
    }

    /// A model request is sent: its first report, and what its end needs. None when nothing is reported.
    pub fn turn_started(&self, request_id: &str, session_id: &str) -> Option<OpenTurn> {
        if !self.turn_reports || self.token.is_none() || self.child {
            return None;
        }
        let open = OpenTurn::new(request_id, self.current_run(), session_id)?;
        self.report_turn(open.started());
        Some(open)
    }

    /// The request ended or was cut off: its last report.
    pub fn turn_ended(&self, open: Option<OpenTurn>, end: &TurnEnd) {
        if let Some(open) = open {
            self.report_turn(open.ended(end, self.token.as_deref()));
        }
    }

    fn report_turn(&self, fields: Value) {
        // The envelope adds well under a kilobyte. A report that would pass the limit is dropped whole.
        if serde_json::to_vec(&fields).map_or(true, |b| b.len() + 1024 > MAX_TURN_REPORT_BYTES) {
            return;
        }
        self.report("RunnerTurn", fields);
    }

    /// Run and approval ids from `ids` instead of fresh UUIDs, for a test that compares hooks with fixtures.
    #[cfg(test)]
    fn with_ids(mut self, ids: impl Fn() -> String + Send + Sync + 'static) -> Self {
        self.ids = Arc::new(ids);
        self
    }

    /// The assignment to name on every hook: `DOJO_ASSIGNMENT`, when it is a canonical lowercase UUID. Anything else
    /// is left out, and the pane works as an ordinary one.
    pub fn with_assignment(mut self, raw: Option<&str>) -> Self {
        self.assignment = raw.and_then(canonical_assignment);
        self
    }

    fn run_lock(&self) -> std::sync::MutexGuard<'_, Option<String>> {
        self.run.lock().unwrap_or_else(|e| e.into_inner())
    }

    pub(crate) fn current_run(&self) -> Option<String> {
        self.run_lock().clone()
    }

    /// Puts the run under way, when there is one, into a hook's fields.
    fn with_run(&self, mut extra: Value) -> Value {
        if let (Some(run), Some(map)) = (self.current_run(), extra.as_object_mut()) {
            map.insert("run_id".into(), json!(run));
        }
        extra
    }

    pub fn is_enabled(&self) -> bool {
        self.token.is_some()
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    fn enqueue_hook(&self, event: &str, extra: Value, ack: Option<oneshot::Sender<bool>>) -> bool {
        let Some(token) = self.token.clone().filter(|_| !self.child) else {
            return false;
        };
        let mut guard = self.hook_tx.lock().unwrap_or_else(|e| e.into_inner());
        let seq = self.hook_seq.fetch_add(1, Ordering::SeqCst);
        let payload = build_payload(event, extra, seq, self.assignment.as_deref());

        let needs_spawn = guard.as_ref().map(|tx| tx.is_closed()).unwrap_or(true);
        if needs_spawn {
            let (tx, mut rx) = mpsc::unbounded_channel::<QueuedHook>();
            let endpoint = format!("{}/hook", self.base_url);
            let client = self.client.clone();
            if let Ok(handle) = tokio::runtime::Handle::try_current() {
                handle.spawn(async move {
                    while let Some(item) = rx.recv().await {
                        let ok = client
                            .post(&endpoint)
                            .header("Content-Type", "application/json")
                            .header("X-Dojo-Token", &token)
                            .json(&item.body)
                            .send()
                            .await
                            .map(|r| r.status().is_success())
                            .unwrap_or(false);
                        if let Some(done) = item.ack {
                            let _ = done.send(ok);
                        }
                    }
                });
                *guard = Some(tx);
            } else {
                return false;
            }
        }
        if let Some(tx) = guard.as_ref() {
            tx.send(QueuedHook { body: payload, ack }).is_ok()
        } else {
            false
        }
    }

    /// Fire-and-forget hook notification delivered sequentially (FIFO) with a
    /// monotonic `seq` counter so rapid hooks (e.g. `SessionStart` + `TaskProgress`
    /// clear) cannot race or arrive out of order while never stalling the harness.
    pub fn report(&self, event: &str, extra: Value) {
        let _ = self.enqueue_hook(event, extra, None);
    }

    /// Awaitable hook delivery routed through the same FIFO queue as [`Self::report`]
    /// so awaited hooks (such as graceful-shutdown `Stop`) never overtake earlier queued hooks.
    pub async fn report_sync(&self, event: &str, extra: Value) -> bool {
        let (ack_tx, ack_rx) = oneshot::channel();
        if !self.enqueue_hook(event, extra, Some(ack_tx)) {
            return false;
        }
        ack_rx.await.unwrap_or(false)
    }

    /// `mode` is the permission mode in effect, after flags and settings.
    pub fn session_start(&self, model: &str, session_id: &str, mode: PermissionMode, unattended: bool) {
        self.report(
            "SessionStart",
            json!({ "model": model, "session_id": session_id, "permission_mode": mode.as_str(), "unattended": unattended }),
        );
    }

    pub fn user_input_submitted(&self, prompt: &str) {
        self.report("UserInputSubmitted", json!({ "prompt": prompt }));
    }

    /// Note: Dojo's `Bus.swift` records `session_id` on non-SessionStart hooks so
    /// restarting a pane can resume only sessions that actually ran a turn.
    /// A run begins: it gets an id of its own, named on its hooks until its `Stop`.
    pub fn agent_running(&self, session_id: &str, prompt: &str, mode: PermissionMode) {
        let run = (self.ids)();
        *self.run_lock() = Some(run.clone());
        self.report(
            "UserPromptSubmit",
            json!({ "session_id": session_id, "prompt": prompt, "run_id": run, "permission_mode": mode.as_str() }),
        );
    }

    /// The terminal asks the owner. The answer is told with [`Self::permission_resolved`] under the id this returns,
    /// one of its own for this prompt.
    pub fn permission_request(&self, ask: &PermissionAsk) -> String {
        let approval = (self.ids)();
        let mut extra = serde_json::Map::new();
        extra.insert("tool".into(), json!(ask.tool));
        extra.insert("approval_id".into(), json!(approval));
        if let Some(id) = safe_call_id(ask.tool_call_id) {
            extra.insert("tool_call_id".into(), json!(id));
        }
        ask.paths.put(&mut extra);
        self.report("PermissionRequest", self.with_run(Value::Object(extra)));
        approval
    }

    /// What the owner answered at the terminal for the prompt with this id.
    /// `by` is who answered. The desktop can only have allowed once or denied.
    pub fn permission_resolved(&self, approval_id: &str, tool: &str, decision: &str, by: AnsweredBy) {
        let extra = json!({ "approval_id": approval_id, "tool": tool, "decision": decision, "by": by.as_str() });
        self.report("PermissionResolved", self.with_run(extra));
    }

    /// Marks the Dojo pane as needing owner input (maps to `.prompt` attention in Dojo's `HookMapping`).
    pub fn needs_input(&self, tool: &str, question: &str) {
        self.report(
            "Notification",
            json!({
                "notification_type": "agent_needs_input",
                "tool": tool,
                "question": question,
            }),
        );
    }

    pub fn post_tool_use(&self, tool: &str, used: &ToolUse) {
        let mut extra = serde_json::Map::new();
        extra.insert("tool".into(), json!(tool));
        if let Some(id) = safe_call_id(used.tool_call_id) {
            extra.insert("tool_call_id".into(), json!(id));
        }
        let status: &'static str = used.status.into();
        extra.insert("status".into(), json!(status));
        extra.insert("effect".into(), json!(used.status.effect(tool)));
        used.paths.put(&mut extra);
        self.report("PostToolUse", self.with_run(Value::Object(extra)));
    }

    /// Only the desktop asks for a copy of the final visible reply.
    pub fn agent_answered(&self, session_id: &str, answer: &str) {
        let mut fields = json!({ "session_id": session_id });
        if std::env::var("DOJO_STUDIO").as_deref() == Ok("1") && answer.len() <= 32768 && !answer.is_empty() {
            fields["last_assistant_message"] = json!(answer);
        }
        self.report("Stop", self.stop_fields(fields, StopKind::TurnEnded));
    }

    pub fn agent_stopped(&self, session_id: &str, kind: StopKind) {
        self.report("Stop", self.stop_fields(json!({ "session_id": session_id }), kind));
    }

    /// A `Stop` hook's fields: `extra` as before, how the run ended, and the run, which ends here.
    pub fn stop_fields(&self, extra: Value, kind: StopKind) -> Value {
        let mut extra = self.with_run(extra);
        *self.run_lock() = None;
        if let Some(map) = extra.as_object_mut() {
            map.insert("stop_kind".into(), json!(kind.as_str()));
        }
        extra
    }

    /// Reports structured task checklist progress to Dojo so panes and Bocka claims can surface it.
    pub fn task_progress(
        &self,
        session_id: &str,
        done: usize,
        total: usize,
        active: Option<&str>,
        tasks: &[TaskItem],
    ) {
        self.report(
            "TaskProgress",
            json!({
                "session_id": session_id,
                "done": done,
                "total": total,
                "active": active,
                "tasks": tasks,
            }),
        );
    }

    /// Calls a Dojo bus operation (`/panes`, `/send`, `/read`, `/state`, `/watch`).
    pub async fn call_bus(&self, op: &str, body: Value) -> Result<Value> {
        let token = self
            .token
            .as_deref()
            .ok_or_else(|| anyhow!("Not connected to a Xyntetik Dojo bus (DOJO_TOKEN is unset)"))?;
        let url = format!("{}/{}", self.base_url, op.trim_start_matches('/'));
        let resp = self
            .client
            .post(&url)
            .header("Content-Type", "application/json")
            .header("X-Dojo-Token", token)
            .json(&body)
            .send()
            .await?;
        let status = resp.status();
        let raw = resp.text().await.unwrap_or_default();
        if !status.is_success() {
            return Err(anyhow!("Dojo bus /{op} failed ({status}): {raw}"));
        }
        let val = serde_json::from_str(&raw).unwrap_or_else(|_| json!({ "raw": raw }));
        Ok(val)
    }

    pub async fn list_panes(&self) -> Result<Value> {
        self.call_bus("panes", json!({})).await
    }

    pub async fn send_pane(
        &self,
        pane: &str,
        text: Option<&str>,
        msg_type: Option<&str>,
        fields: Option<&Value>,
    ) -> Result<Value> {
        let mut body = json!({ "pane": pane });
        if let Some(t) = msg_type {
            body["type"] = json!(t);
            if let Some(f) = fields {
                body["fields"] = f.clone();
            }
        } else if let Some(txt) = text {
            body["text"] = json!(txt);
        }
        self.call_bus("send", body).await
    }

    pub async fn read_pane(&self, pane: &str, lines: u64) -> Result<Value> {
        self.call_bus("read", json!({ "pane": pane, "lines": lines }))
            .await
    }

    pub async fn watch_pane(&self, pane: &str) -> Result<Value> {
        self.call_bus("watch", json!({ "pane": pane })).await
    }
}

fn build_payload(event: &str, extra: Value, seq: u64, assignment: Option<&str>) -> Value {
    let mut map = match extra {
        Value::Object(m) => m,
        _ => serde_json::Map::new(),
    };
    map.insert(
        "hook_event_name".to_string(),
        Value::String(event.to_string()),
    );
    map.insert("seq".to_string(), json!(seq));
    map.insert("v".to_string(), json!(HOOK_SCHEMA));
    if let Some(assignment) = assignment {
        map.insert("assignment_id".to_string(), json!(assignment));
    }
    Value::Object(map)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[tokio::test]
    async fn reports_hooks_and_calls_bus_operations() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();

        let server = tokio::spawn(async move {
            let mut paths = Vec::new();
            for _ in 0..2 {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut buf = vec![0u8; 4096];
                let n = sock.read(&mut buf).await.unwrap();
                let req = String::from_utf8_lossy(&buf[..n]).to_string();
                let first = req.lines().next().unwrap_or("").to_string();
                paths.push(first.clone());
                let body = if first.starts_with("POST /panes") {
                    r#"{"you":"deshi-1","panes":[{"name":"deshi-1","state":"running"}]}"#
                } else {
                    "ok"
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                let _ = sock.write_all(resp.as_bytes()).await;
            }
            paths
        });

        let bus = DojoBus::new(Some("secret-tok".into()), port);
        let ok = bus
            .report_sync("SessionStart", json!({ "model": "kvist-14b" }))
            .await;
        assert!(ok);

        let panes = bus.list_panes().await.unwrap();
        assert_eq!(panes["you"], "deshi-1");

        let paths = server.await.unwrap();
        assert!(paths[0].starts_with("POST /hook"));
        assert!(paths[1].starts_with("POST /panes"));
    }

    #[tokio::test]
    async fn reports_hooks_in_fifo_order_with_monotonic_seq() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();

        let server = tokio::spawn(async move {
            let mut received = Vec::new();
            for i in 0..5 {
                let (mut sock, _) = listener.accept().await.unwrap();
                let mut raw = Vec::new();
                let mut buf = [0u8; 4096];
                let mut header_end = None;
                let mut content_len = None;
                loop {
                    let n = sock.read(&mut buf).await.unwrap();
                    if n == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..n]);
                    if header_end.is_none() {
                        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
                            header_end = Some(pos + 4);
                            let hdr = String::from_utf8_lossy(&raw[..pos]);
                            for line in hdr.lines() {
                                if let Some((k, v)) = line.split_once(':') {
                                    if k.eq_ignore_ascii_case("content-length") {
                                        content_len = v.trim().parse::<usize>().ok();
                                    }
                                }
                            }
                        }
                    }
                    if let (Some(he), Some(cl)) = (header_end, content_len) {
                        if raw.len() >= he + cl {
                            break;
                        }
                    }
                }
                // Delay the queued UserPromptSubmit response to prove a subsequent report_sync
                // waits behind the FIFO queue instead of overtaking it.
                if i == 3 {
                    tokio::time::sleep(Duration::from_millis(60)).await;
                }
                if let Some(he) = header_end {
                    let val: Value = serde_json::from_slice(&raw[he..]).unwrap();
                    received.push((
                        val["hook_event_name"].as_str().unwrap().to_string(),
                        val["seq"].as_u64().unwrap(),
                        val["total"].as_u64(),
                    ));
                }
                let _ = sock
                    .write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok")
                    .await;
            }
            received
        });

        let bus = DojoBus::new(Some("tok".into()), port);
        bus.session_start("kvist-14b", "s1", PermissionMode::Manual, false);
        bus.task_progress("s1", 1, 3, Some("Step 1"), &[]);
        bus.task_progress("s1", 0, 0, None, &[]);
        bus.agent_running("s2", "do work", PermissionMode::Manual);
        let stop_ok = bus.report_sync("Stop", json!({ "session_id": "s2" })).await;
        assert!(stop_ok);

        let received = tokio::time::timeout(Duration::from_secs(5), server)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(
            received,
            vec![
                ("SessionStart".into(), 1, None),
                ("TaskProgress".into(), 2, Some(3)),
                ("TaskProgress".into(), 3, Some(0)),
                ("UserPromptSubmit".into(), 4, None),
                ("Stop".into(), 5, None),
            ]
        );
    }

    // ---------------------------------------------------------------- hook metadata v1

    const SESSION: &str = "11111111-1111-4111-8111-111111111111";
    const ASSIGNMENT: &str = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa";

    fn fixtures() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../Tests/contract/deshi-hooks")
    }

    /// Synthetic ids in the order they are asked for: the run first, then the approval.
    fn fixture_ids() -> impl Fn() -> String + Send + Sync + 'static {
        let next = Arc::new(AtomicU64::new(1));
        move || format!("00000000-0000-4000-8000-{:012x}", next.fetch_add(1, Ordering::SeqCst))
    }

    /// A server that takes `n` hooks and gives their bodies, in the order they came.
    async fn taken(n: usize) -> (u16, tokio::task::JoinHandle<Vec<Value>>) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let mut bodies = Vec::new();
            for _ in 0..n {
                let (mut sock, _) = listener.accept().await.unwrap();
                let (mut raw, mut buf) = (Vec::new(), [0u8; 4096]);
                loop {
                    let got = sock.read(&mut buf).await.unwrap();
                    if got == 0 {
                        break;
                    }
                    raw.extend_from_slice(&buf[..got]);
                    let text = String::from_utf8_lossy(&raw).to_string();
                    let Some(end) = text.find("\r\n\r\n") else { continue };
                    let length = text[..end]
                        .lines()
                        .find_map(|l| l.to_ascii_lowercase().strip_prefix("content-length:").map(|v| v.trim().parse::<usize>().unwrap()))
                        .unwrap_or(0);
                    if raw.len() >= end + 4 + length {
                        bodies.push(serde_json::from_slice(&raw[end + 4..end + 4 + length]).unwrap());
                        break;
                    }
                }
                let _ = sock.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok").await;
            }
            bodies
        });
        (port, server)
    }

    /// One whole run in a pane that Dojo started for a Bocka assignment: start, prompt, a write the owner allows,
    /// its result, a checklist step and the end of the turn.
    async fn one_lifecycle(assignment: Option<&str>) -> Vec<Value> {
        let (port, server) = taken(7).await;
        let bus = DojoBus::new(Some("tok".into()), port).with_assignment(assignment).with_ids(fixture_ids());
        let work = Path::new("/work");
        let files = WorkspacePaths::of(work, &[], &["src/main.rs"]);
        bus.session_start("example-model", SESSION, PermissionMode::Manual, false);
        bus.agent_running(SESSION, "Fix the failing test.", PermissionMode::Manual);
        let approval = bus.permission_request(&PermissionAsk { tool: "write", tool_call_id: "call_1", paths: files.clone() });
        bus.permission_resolved(&approval, "write", "allow_once", AnsweredBy::Terminal);
        bus.post_tool_use("write", &ToolUse { tool_call_id: "call_1", status: ToolStatus::Changed, paths: files });
        bus.task_progress(SESSION, 1, 2, Some("Run the tests"), &[]);
        bus.agent_stopped(SESSION, StopKind::TurnEnded);
        tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap()
    }

    const LIFECYCLE: [&str; 7] = [
        "01-session-start", "02-user-prompt-submit", "03-permission-request", "04-permission-resolved",
        "05-post-tool-use", "06-task-progress", "07-stop",
    ];

    fn fixture(name: &str) -> Value {
        let path = fixtures().join(name);
        serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|e| panic!("{}: {e}", path.display()))).unwrap()
    }

    /// With DESHI_UPDATE_HOOK_FIXTURES=1 the v1 fixtures are written from what was sent, to be read before they are
    /// committed. Otherwise each hook has to be its fixture, field for field.
    fn compare(sent: &[Value], names: &[String]) {
        assert_eq!(sent.len(), names.len());
        for (body, name) in sent.iter().zip(names) {
            if std::env::var_os("DESHI_UPDATE_HOOK_FIXTURES").is_some() {
                std::fs::write(fixtures().join(name), serde_json::to_string_pretty(body).unwrap() + "\n").unwrap();
            } else {
                assert_eq!(body, &fixture(name), "{name}");
            }
        }
    }

    #[tokio::test]
    async fn the_hooks_of_one_run_are_the_v1_fixtures() {
        let sent = one_lifecycle(Some(ASSIGNMENT)).await;
        compare(&sent, &LIFECYCLE.map(|n| format!("v1/{n}.json")));
        // One assignment and one run throughout; the run ends with its Stop.
        let run = sent[1]["run_id"].as_str().unwrap();
        assert!(sent.iter().all(|b| b["assignment_id"] == json!(ASSIGNMENT) && b["v"] == json!(HOOK_SCHEMA)));
        assert!(sent[1..].iter().filter(|b| b["hook_event_name"] != json!("TaskProgress")).all(|b| b["run_id"] == json!(run)));
        assert_eq!(sent[2]["approval_id"], sent[3]["approval_id"]);
        assert_ne!(sent[2]["approval_id"].as_str(), Some(run));
    }

    /// The desktop allowed or denied: the same hook, `by` naming it. Its fixture is with the decision wire.
    #[tokio::test]
    async fn a_desktop_answer_is_resolved_by_the_desktop() {
        let (port, server) = taken(3).await;
        let bus = DojoBus::new(Some("tok".into()), port).with_assignment(Some(ASSIGNMENT)).with_ids(fixture_ids());
        bus.agent_running(SESSION, "Run the tests.", PermissionMode::Manual);
        let none = WorkspacePaths::of(Path::new("/work"), &[], &[]);
        let approval = bus.permission_request(&PermissionAsk { tool: "bash", tool_call_id: "call_1", paths: none });
        bus.permission_resolved(&approval, "bash", "allow_once", AnsweredBy::Desktop);
        let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
        let name = "../deshi-decide/permission-resolved-desktop.json";
        if std::env::var_os("DESHI_UPDATE_DECIDE_FIXTURES").is_some() {
            std::fs::write(fixtures().join(name), serde_json::to_string_pretty(&sent[2]).unwrap() + "\n").unwrap();
        }
        assert_eq!(sent[2], fixture(name));
        assert_eq!((sent[2]["by"].as_str(), sent[1]["approval_id"].as_str()), (Some("desktop"), Some(approval.as_str())));
    }

    #[tokio::test]
    async fn an_ordinary_pane_names_no_assignment() {
        for raw in [None, Some(""), Some("AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"), Some("{aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa}"),
                    Some("aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaa"), Some("aaaaaaaa_aaaa-4aaa-8aaa-aaaaaaaaaaaa"), Some("not-a-uuid")] {
            let sent = one_lifecycle(raw).await;
            assert!(sent.iter().all(|b| b.get("assignment_id").is_none()), "{raw:?}");
            if raw.is_none() {
                compare(&sent[..1], &["v1/ordinary-session-start.json".to_string()]);
            }
        }
    }

    /// v1 only adds: every field of a v0 hook, as Deshi 0.4.0 sent it, is in the v1 hook of the same event with the
    /// same value, but for `seq`, which counts the hooks of one process.
    #[test]
    fn v1_only_adds_to_what_v0_sent() {
        let mut checked = 0;
        for entry in std::fs::read_dir(fixtures().join("v0")).unwrap() {
            let name = entry.unwrap().file_name().into_string().unwrap();
            let old = fixture(&format!("v0/{name}"));
            let new = LIFECYCLE
                .iter()
                .map(|n| fixture(&format!("v1/{n}.json")))
                .find(|n| n["hook_event_name"] == old["hook_event_name"])
                .unwrap_or_else(|| panic!("no v1 hook for {name}"));
            for (key, value) in old.as_object().unwrap() {
                if key != "seq" {
                    assert_eq!(new.get(key), Some(value), "{name}: {key}");
                }
            }
            checked += 1;
        }
        assert_eq!(checked, 6);
    }

    #[tokio::test]
    async fn a_permission_hook_names_no_command_arguments_or_content() {
        let (port, server) = taken(3).await;
        let bus = DojoBus::new(Some("tok".into()), port).with_ids(fixture_ids());
        bus.permission_request(&PermissionAsk { tool: "bash", tool_call_id: "call_2", paths: WorkspacePaths::default() });
        bus.permission_request(&PermissionAsk { tool: "write", tool_call_id: "bad id; rm -rf /", paths: WorkspacePaths::default() });
        bus.post_tool_use("bash", &ToolUse { tool_call_id: "call_2", status: ToolStatus::Success, paths: WorkspacePaths::default() });
        let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
        let keys = |b: &Value| b.as_object().unwrap().keys().cloned().collect::<Vec<_>>();
        assert_eq!(keys(&sent[0]), ["approval_id", "hook_event_name", "seq", "tool", "tool_call_id", "v"]);
        assert!(sent[1].get("tool_call_id").is_none(), "an id that is no plain token is left out");
        assert_eq!(keys(&sent[2]), ["effect", "hook_event_name", "seq", "status", "tool", "tool_call_id", "v"]);
        assert_eq!(sent[2]["effect"], json!("unknown"), "a shell command is never said to have changed nothing");
        assert!(sent.iter().all(|b| b.get("run_id").is_none()), "no run is under way");
    }

    #[tokio::test]
    async fn a_run_ends_with_its_stop() {
        let (port, server) = taken(4).await;
        let bus = DojoBus::new(Some("tok".into()), port).with_ids(fixture_ids());
        bus.agent_running(SESSION, "p", PermissionMode::Plan);
        let fields = bus.stop_fields(json!({ "session_id": SESSION, "reason": "max_steps", "count": 3, "limit": 3 }), StopKind::Incomplete);
        bus.report("Stop", fields);
        bus.post_tool_use("read", &ToolUse { tool_call_id: "c", status: ToolStatus::Success, paths: WorkspacePaths::default() });
        bus.report_sync("Stop", bus.stop_fields(json!({}), StopKind::Exit)).await;
        let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
        assert_eq!(sent[0]["permission_mode"], json!("plan"));
        assert_eq!((&sent[1]["run_id"], &sent[1]["stop_kind"], &sent[1]["reason"]), (&sent[0]["run_id"], &json!("incomplete"), &json!("max_steps")));
        assert!(sent[2].get("run_id").is_none() && sent[3].get("run_id").is_none());
        assert_eq!(sent[2]["effect"], json!("none"));
        // A Stop names a session only where it did before: the caller's fields are kept as given.
        assert!(sent[3].get("session_id").is_none());
        assert_eq!(sent[3]["stop_kind"], json!("exit"));
    }

    #[test]
    fn paths_are_relative_inside_the_working_folder_and_bounded() {
        let work = Path::new("/work/repo");
        let of = |raws: &[&str]| WorkspacePaths::of(work, &[], raws);
        assert_eq!(of(&["src/a.rs", "./src/b.rs", "/work/repo/c.rs", "src/x/../d.rs", "src/a.rs"]).paths, ["src/a.rs", "src/b.rs", "c.rs", "src/d.rs"]);
        for outside in ["../other/a.rs", "/etc/passwd", "/work/repo/../repo2/a.rs", "src/../../a.rs", ".", "/work/repo", "a\u{7}b.rs"] {
            let got = of(&[outside]);
            assert_eq!((got.paths.len(), got.omitted), (0, 1), "{outside:?}");
        }
        let long = "a/".repeat(MAX_HOOK_PATH_BYTES / 2) + "b.rs";
        assert_eq!(of(&[&long]).omitted, 1);
        let many: Vec<String> = (0..25).map(|i| format!("f{i}.rs")).collect();
        let got = of(&many.iter().map(String::as_str).collect::<Vec<_>>());
        assert_eq!((got.paths.len(), got.omitted), (MAX_HOOK_PATHS, 5));
        // An extra workspace folder is not named relative to the working folder.
        let extra = WorkspacePaths::of(work, &[PathBuf::from("/data")], &["/data/x.csv"]);
        assert_eq!((extra.paths.len(), extra.omitted), (0, 1));
    }

    #[test]
    fn only_a_canonical_lowercase_uuid_is_an_assignment() {
        assert_eq!(canonical_assignment(ASSIGNMENT).as_deref(), Some(ASSIGNMENT));
        for raw in ["", "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA", " aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", "aaaaaaaaaaaa4aaa8aaaaaaaaaaaaaaaa", "gggggggg-aaaa-4aaa-8aaa-aaaaaaaaaaaa"] {
            assert_eq!(canonical_assignment(raw), None, "{raw:?}");
        }
    }

    /// Timestamps are the moment's: each has to be a UTC time to the millisecond, and is then read as the fixture's.
    fn with_fixture_times(mut body: Value, fixture: &Value) -> Value {
        for key in ["sent_at", "first_visible_at", "ended_at"] {
            let (Some(got), Some(want)) = (body["turn"].get(key).cloned(), fixture["turn"].get(key)) else { continue };
            if let Some(text) = got.as_str() {
                assert!(chrono::DateTime::parse_from_rfc3339(text).is_ok() && text.ends_with('Z') && text.len() == 24, "{key}: {text}");
                body["turn"][key] = want.clone();
            }
        }
        body
    }

    #[tokio::test]
    async fn a_pane_with_a_runner_role_reports_each_request_of_its_run() {
        let (port, server) = taken(4).await;
        let bus = DojoBus::new(Some("tok".into()), port)
            .with_assignment(Some(ASSIGNMENT))
            .with_ids(fixture_ids())
            .with_runner_role(Some("primary"));
        bus.agent_running(SESSION, "Fix the failing test.", PermissionMode::Manual);
        let open = bus.turn_started("dojo-0123456789ab", SESSION);
        let usage = json!({ "prompt_tokens": 512, "completion_tokens": 48, "total_tokens": 560 });
        let telemetry = json!({ "prompt_cached_tokens": 400, "prompt_eval_tokens": 112, "generation_seconds": 0.8,
                                "prompt_reuse": "extended", "timing": { "prefill_seconds": 0.2, "prefill_tokens": 112 } });
        let end = TurnEnd { first_visible_seconds: Some(0.3), finish_reason: Some("stop"), usage: Some(&usage),
                            telemetry: Some(&telemetry), cut_off: false };
        bus.turn_ended(open, &end);
        bus.agent_stopped(SESSION, StopKind::TurnEnded);
        let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
        let names = ["v1/runner-turn-sent.json", "v1/runner-turn-ended.json"];
        let normalized: Vec<Value> = if std::env::var_os("DESHI_UPDATE_HOOK_FIXTURES").is_some() {
            sent[1..3].to_vec()
        } else {
            sent[1..3].iter().zip(names).map(|(b, n)| with_fixture_times(b.clone(), &fixture(n))).collect()
        };
        compare(&normalized, &names.map(String::from));
        assert!(sent[1..3].iter().all(|b| b["turn"]["run_id"] == sent[0]["run_id"] && b["turn"]["session_id"] == json!(SESSION)));
        assert!(sent[2]["turn"]["sent_at"].as_str() <= sent[2]["turn"]["ended_at"].as_str());
    }

    #[tokio::test]
    async fn a_pane_without_a_runner_role_reports_no_request() {
        for role in [None, Some(""), Some("remote")] {
            let (port, server) = taken(1).await;
            let bus = DojoBus::new(Some("tok".into()), port).with_runner_role(role);
            let open = bus.turn_started("dojo-1", SESSION);
            assert!(open.is_none(), "{role:?}");
            bus.turn_ended(open, &TurnEnd::default());
            bus.report_sync("Stop", json!({})).await;
            let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
            assert_eq!(sent[0]["hook_event_name"], json!("Stop"), "{role:?}");
        }
        // Nor one without a bus to tell.
        assert!(DojoBus::new(None, 1).with_runner_role(Some("primary")).turn_started("dojo-1", SESSION).is_none());
    }

    #[tokio::test]
    async fn a_deshi_started_by_a_tool_posts_no_hooks_and_keeps_the_bus_tools() {
        let (port, server) = taken(1).await;
        let bus = DojoBus::new(Some("tok".into()), port).with_runner_role(Some("primary")).as_tool_child(true);
        bus.session_start("example-model", SESSION, PermissionMode::Auto, false);
        bus.agent_running(SESSION, "p", PermissionMode::Auto);
        assert!(bus.turn_started("dojo-1", SESSION).is_none());
        assert!(!bus.report_sync("Stop", json!({})).await);
        // The one request the server takes is the bus operation.
        let _ = bus.list_panes().await;
        let sent = tokio::time::timeout(Duration::from_secs(5), server).await.unwrap().unwrap();
        assert_eq!(sent.len(), 1);
        assert!(sent[0].get("hook_event_name").is_none(), "{:?}", sent[0]);
    }
}
