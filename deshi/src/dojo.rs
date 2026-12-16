use crate::tasks::TaskItem;
use anyhow::{Result, anyhow};
use serde_json::{Value, json};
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

/// Native client for the Xyntetik Dojo loopback supervisor bus.
/// Supports both state hooks (`/hook`, delivered FIFO with monotonic `seq`)
/// and first-class peer bus operations (`/panes`, `/send`, `/read`, `/state`, `/watch`).
#[derive(Clone, Debug)]
pub struct DojoBus {
    token: Option<String>,
    base_url: String,
    client: reqwest::Client,
    hook_seq: Arc<AtomicU64>,
    hook_tx: Arc<Mutex<Option<mpsc::UnboundedSender<QueuedHook>>>>,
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
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.token.is_some()
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    fn enqueue_hook(&self, event: &str, extra: Value, ack: Option<oneshot::Sender<bool>>) -> bool {
        let Some(token) = self.token.clone() else {
            return false;
        };
        let mut guard = self.hook_tx.lock().unwrap_or_else(|e| e.into_inner());
        let seq = self.hook_seq.fetch_add(1, Ordering::SeqCst);
        let payload = build_payload(event, extra, seq);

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

    pub fn session_start(&self, model: &str, session_id: &str) {
        self.report(
            "SessionStart",
            json!({ "model": model, "session_id": session_id }),
        );
    }

    pub fn user_input_submitted(&self, prompt: &str) {
        self.report("UserInputSubmitted", json!({ "prompt": prompt }));
    }

    /// Note: Dojo's `Bus.swift` records `session_id` on non-SessionStart hooks so
    /// restarting a pane can resume only sessions that actually ran a turn.
    pub fn agent_running(&self, session_id: &str, prompt: &str) {
        self.report(
            "UserPromptSubmit",
            json!({ "session_id": session_id, "prompt": prompt }),
        );
    }

    pub fn permission_request(&self, tool: &str) {
        self.report("PermissionRequest", json!({ "tool": tool }));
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

    pub fn post_tool_use(&self, tool: &str) {
        self.report("PostToolUse", json!({ "tool": tool }));
    }

    pub fn agent_stopped(&self, session_id: &str) {
        self.report("Stop", json!({ "session_id": session_id }));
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

fn build_payload(event: &str, extra: Value, seq: u64) -> Value {
    let mut map = match extra {
        Value::Object(m) => m,
        _ => serde_json::Map::new(),
    };
    map.insert(
        "hook_event_name".to_string(),
        Value::String(event.to_string()),
    );
    map.insert("seq".to_string(), json!(seq));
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
        bus.session_start("kvist-14b", "s1");
        bus.task_progress("s1", 1, 3, Some("Step 1"), &[]);
        bus.task_progress("s1", 0, 0, None, &[]);
        bus.agent_running("s2", "do work");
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
}
