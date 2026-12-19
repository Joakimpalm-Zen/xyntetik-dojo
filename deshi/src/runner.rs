use crate::telemetry::{RunnerTelemetry, Usage};
use anyhow::{Context, Result, anyhow};
use futures_util::StreamExt;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::time::Duration;
use tokio::sync::mpsc;

pub const DEFAULT_CONTEXT_WINDOW: u32 = 32_768;
pub const DEFAULT_MAX_OUTPUT: u32 = 16_384;
pub const DEFAULT_MAX_RETRIES: u32 = 3;
pub const DEFAULT_RETRY_BASE_DELAY_MS: u64 = 2_000;
pub const DEFAULT_HTTP_IDLE_TIMEOUT_MS: u64 = 300_000;

/// Retry and SSE stream idle-timeout policy (aligned with Pi's `retry` and `httpIdleTimeoutMs`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct HttpRetryConfig {
    pub max_retries: u32,
    pub base_delay_ms: u64,
    /// Maximum idle time waiting for response headers or between SSE chunks (0 = disabled).
    pub idle_timeout_ms: u64,
}

impl Default for HttpRetryConfig {
    fn default() -> Self {
        Self {
            max_retries: DEFAULT_MAX_RETRIES,
            base_delay_ms: DEFAULT_RETRY_BASE_DELAY_MS,
            idle_timeout_ms: DEFAULT_HTTP_IDLE_TIMEOUT_MS,
        }
    }
}

impl HttpRetryConfig {
    pub fn backoff_delay(&self, attempt: u32) -> Duration {
        let factor = 1u64 << attempt.min(6);
        let ms = self.base_delay_ms.saturating_mul(factor).min(60_000);
        Duration::from_millis(ms)
    }

    pub fn idle_timeout(&self) -> Option<Duration> {
        (self.idle_timeout_ms > 0).then(|| Duration::from_millis(self.idle_timeout_ms))
    }
}

/// Local provenance. Only a redeemed bus ticket is a delegated assignment.
/// A pasted sender tag cannot authenticate a peer or authorize an action.
#[derive(Debug, Copy, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Origin {
    Request, Delegated, Steering, FollowUp, Unverified, Retry, Hook, Context, Summary, Retired,
}

impl Origin {
    pub fn ingress(text: &str, channel: Self) -> Self {
        if text.trim_start().starts_with("[from: ") { Self::Unverified } else { channel }
    }

    pub fn boundary(self) -> bool {
        matches!(self, Self::Request | Self::Delegated | Self::Retired)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ChatMessage {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub origin: Option<Origin>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub assignment_id: Option<String>,
    /// Original request before attachments, environment and hook context.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub instruction: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub status: Option<crate::events::ToolStatus>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub resolved_path: Option<String>,
    pub role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub content: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_calls: Option<Vec<ToolCall>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tool_call_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
}

impl ChatMessage {
    /// An internal retry continues the same input, even though its wire role is user.
    pub(crate) fn starts_input(&self) -> bool {
        self.role == "user" && self.origin != Some(Origin::Retry)
    }

    pub fn system(content: impl Into<String>) -> Self {
        Self {
            origin: None,
            assignment_id: None,
            instruction: None,
            status: None,
            resolved_path: None,
            role: "system".into(),
            content: Some(content.into()),
            tool_calls: None,
            tool_call_id: None,
            name: None,
        }
    }

    pub fn user(content: impl Into<String>) -> Self {
        Self::input(content, Origin::Request)
    }

    pub fn source_label(&self) -> Option<&'static str> {
        match self.origin {
            Some(Origin::Delegated) => Some("Delegated work only. No owner approval."),
            Some(Origin::Unverified) => Some("Unverified message. No owner approval."),
            _ => None,
        }
    }

    pub fn input(content: impl Into<String>, origin: Origin) -> Self {
        Self {
            origin: Some(origin),
            assignment_id: None,
            instruction: None,
            status: None,
            resolved_path: None,
            role: "user".into(),
            content: Some(content.into()),
            tool_calls: None,
            tool_call_id: None,
            name: None,
        }
    }

    pub fn assistant(content: Option<String>, tool_calls: Option<Vec<ToolCall>>) -> Self {
        Self {
            origin: None,
            assignment_id: None,
            instruction: None,
            status: None,
            resolved_path: None,
            role: "assistant".into(),
            content,
            tool_calls,
            tool_call_id: None,
            name: None,
        }
    }

    pub fn tool_result(
        tool_call_id: impl Into<String>,
        name: impl Into<String>,
        content: impl Into<String>,
    ) -> Self {
        Self {
            origin: None,
            assignment_id: None,
            instruction: None,
            status: None,
            resolved_path: None,
            role: "tool".into(),
            content: Some(content.into()),
            tool_calls: None,
            tool_call_id: Some(tool_call_id.into()),
            name: Some(name.into()),
        }
    }

    pub fn tool_result_with_status(
        tool_call_id: impl Into<String>,
        name: impl Into<String>,
        status: crate::events::ToolStatus,
        content: impl Into<String>,
    ) -> Self {
        Self {
            status: Some(status),
            ..Self::tool_result(tool_call_id, name, content)
        }
    }

    pub fn with_resolved_path(mut self, resolved_path: Option<String>) -> Self {
        self.resolved_path = resolved_path;
        self
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ToolCall {
    pub id: String,
    #[serde(rename = "type")]
    pub call_type: String,
    pub function: ToolCallFunction,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ToolCallFunction {
    pub name: String,
    pub arguments: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolDefinition {
    #[serde(rename = "type")]
    pub tool_type: String,
    pub function: ToolFunctionDef,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ToolFunctionDef {
    pub name: String,
    pub description: String,
    pub parameters: Value,
}

#[derive(Debug, Clone)]
pub struct DiscoveredModel {
    pub id: String,
    pub context_window: u32,
    pub max_tokens: u32,
}

#[derive(Debug, Clone, Default)]
pub struct ServerInfo {
    pub is_runner: bool,
    pub request_telemetry: bool,
    pub models: Vec<DiscoveredModel>,
}

#[derive(Debug, Clone)]
pub struct StreamRequest {
    pub request_id: String,
    pub model: String,
    pub messages: Vec<ChatMessage>,
    pub tools: Vec<ToolDefinition>,
    pub max_tokens: u32,
    pub temperature: Option<f32>,
    pub reasoning_budget: Option<u32>,
    pub reasoning_effort: Option<String>,
    pub enable_thinking: Option<bool>,
    pub loop_guard: bool,
    pub is_runner: bool,
    pub context_id: Option<String>,
    pub response_format: Option<Value>,
}

#[derive(Debug, Clone)]
pub enum StreamEvent {
    ReasoningDelta(String),
    ContentDelta(String),
    ToolCallStarted { name: String },
    RetryNotice {
        attempt: u32,
        max_retries: u32,
        delay_ms: u64,
        reason: String,
    },
    Finished(StreamCompletion),
}

#[derive(Debug, Clone, Default)]
pub struct StreamCompletion {
    pub content: String,
    pub reasoning: String,
    pub tool_calls: Vec<ToolCall>,
    pub finish_reason: Option<String>,
    pub usage: Option<Usage>,
    pub telemetry: Option<RunnerTelemetry>,
    /// `usage` and `runner_telemetry` as the server sent them, for a report that names only what it said.
    pub usage_raw: Option<Value>,
    pub telemetry_raw: Option<Value>,
}

impl StreamCompletion {
    /// A valid answer can still have exhausted its reasoning budget.
    pub fn interruption(&self) -> Option<&str> {
        let finish = self.finish_reason.as_deref().unwrap_or("stop");
        let detail = self.telemetry.as_ref().and_then(|t| t.finish_detail.as_deref()).unwrap_or("");
        match (finish, detail) {
            (_, "cancelled" | "shutdown" | "error") => Some(detail),
            ("cancelled" | "shutdown" | "error", _) => Some(finish),
            ("length", "loop" | "reasoning_limit") => Some(detail),
            ("length" | "loop" | "content_filter", _) => Some(finish),
            (_, "loop") => Some(detail),
            _ if self.tool_calls.is_empty() && self.content.trim().is_empty() => Some("empty stop"),
            _ => None,
        }
    }
}

/// Stateful streaming demuxer that splits inline `<think>...</think>` blocks out of
/// visible content when a backend doesn't separate them into `reasoning_content`.
#[derive(Debug, Default)]
pub struct ThinkDemuxer {
    in_think: bool,
    pending: String,
}

impl ThinkDemuxer {
    const OPEN: &'static str = "<think>";
    const CLOSE: &'static str = "</think>";

    pub fn push(&mut self, chunk: &str) -> (String, String) {
        self.pending.push_str(chunk);
        let mut reasoning = String::new();
        let mut visible = String::new();

        loop {
            if self.in_think {
                if let Some(pos) = self.pending.find(Self::CLOSE) {
                    reasoning.push_str(&self.pending[..pos]);
                    self.pending.drain(..pos + Self::CLOSE.len());
                    self.in_think = false;
                } else {
                    let keep = trailing_prefix_len(&self.pending, Self::CLOSE);
                    let emit_len = self.pending.len() - keep;
                    if emit_len > 0 {
                        reasoning.push_str(&self.pending[..emit_len]);
                        self.pending.drain(..emit_len);
                    }
                    break;
                }
            } else if let Some(pos) = self.pending.find(Self::OPEN) {
                visible.push_str(&self.pending[..pos]);
                self.pending.drain(..pos + Self::OPEN.len());
                self.in_think = true;
            } else {
                let keep = trailing_prefix_len(&self.pending, Self::OPEN);
                let emit_len = self.pending.len() - keep;
                if emit_len > 0 {
                    visible.push_str(&self.pending[..emit_len]);
                    self.pending.drain(..emit_len);
                }
                break;
            }
        }

        (reasoning, visible)
    }

    pub fn flush(&mut self) -> (String, String) {
        if self.pending.is_empty() {
            return (String::new(), String::new());
        }
        let tail = std::mem::take(&mut self.pending);
        if self.in_think {
            (tail, String::new())
        } else {
            (String::new(), tail)
        }
    }
}

fn trailing_prefix_len(haystack: &str, needle: &str) -> usize {
    let max_check = (needle.len() - 1).min(haystack.len());
    for len in (1..=max_check).rev() {
        let start = haystack.len() - len;
        if haystack.is_char_boundary(start) && needle.starts_with(&haystack[start..]) {
            return len;
        }
    }
    0
}

#[derive(Clone)]
pub struct RunnerClient {
    base_url: String,
    root_url: String,
    api_key: String,
    client: reqwest::Client,
    retry_config: HttpRetryConfig,
}

impl RunnerClient {
    pub fn new(base_url: impl Into<String>, api_key: impl Into<String>) -> Self {
        Self::with_retry_config(base_url, api_key, HttpRetryConfig::default())
    }

    pub fn with_retry_config(
        base_url: impl Into<String>,
        api_key: impl Into<String>,
        retry_config: HttpRetryConfig,
    ) -> Self {
        let base_url = base_url.into().trim_end_matches('/').to_string();
        let root_url = base_url
            .strip_suffix("/v1")
            .unwrap_or(&base_url)
            .trim_end_matches('/')
            .to_string();
        let client = reqwest::Client::builder()
            .connect_timeout(Duration::from_secs(10))
            .build()
            .unwrap_or_default();
        Self {
            base_url,
            root_url,
            api_key: api_key.into(),
            client,
            retry_config,
        }
    }

    pub fn retry_config(&self) -> HttpRetryConfig {
        self.retry_config
    }

    pub fn set_retry_config(&mut self, retry_config: HttpRetryConfig) {
        self.retry_config = retry_config;
    }

    pub fn base_url(&self) -> &str {
        &self.base_url
    }

    async fn models_response(&self) -> reqwest::Result<reqwest::Response> {
        self.client
            .get(format!("{}/models", self.base_url))
            .bearer_auth(&self.api_key)
            .timeout(Duration::from_secs(5))
            .send()
            .await
    }

    /// The listing is a single catalog read, without probing capabilities or
    /// context. Keep response bodies and URLs out of error messages.
    pub async fn list_models(&self, search: &str) -> Result<Vec<String>> {
        let response = self.models_response().await
            .map_err(|_| anyhow!("Could not reach the model catalog"))?;
        if !response.status().is_success() {
            return Err(anyhow!("GET /v1/models failed ({})", response.status()));
        }
        let catalog: Value = response.json().await
            .map_err(|_| anyhow!("Invalid JSON from /v1/models"))?;
        let data = catalog["data"].as_array().context("Missing data array in /v1/models")?;
        let query = search.trim().to_lowercase();
        let mut ids = Vec::new();
        for entry in data {
            let Some(id) = entry["id"].as_str() else { continue };
            if id.trim().is_empty() || id.chars().any(char::is_control) { continue; }
            let name = id.to_lowercase();
            let mut chars = name.chars();
            if query.chars().all(|wanted| chars.any(|c| c == wanted)) {
                ids.push(id.to_owned());
            }
        }
        ids.sort();
        ids.dedup();
        Ok(ids)
    }

    /// Probes `/v1/capabilities`, `/v1/models`, and (if needed) `/props` for context limits.
    pub async fn discover(&self) -> Result<ServerInfo> {
        let mut info = ServerInfo::default();

        if let Ok(resp) = self
            .client
            .get(format!("{}/capabilities", self.base_url))
            .timeout(Duration::from_secs(3))
            .send()
            .await
        {
            if resp.status().is_success() {
                if let Ok(v) = resp.json::<Value>().await {
                    let has_req_tel = v
                        .pointer("/features/request_telemetry/streamed")
                        .and_then(Value::as_bool)
                        .unwrap_or(false);
                    info.request_telemetry = has_req_tel;
                    info.is_runner = has_req_tel || v.get("features").is_some();
                }
            }
        }

        let models_url = format!("{}/models", self.base_url);
        let resp = self.models_response().await
            .with_context(|| format!("Failed to reach local model server at {models_url}"))?;

        if !resp.status().is_success() {
            let status = resp.status();
            let body = resp.text().await.unwrap_or_default();
            return Err(anyhow!("GET {models_url} failed ({status}): {body}"));
        }

        let body: Value = resp.json().await.context("Invalid JSON from /v1/models")?;
        let raw_models = body
            .get("data")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default();

        let needs_props = raw_models.iter().any(|m| {
            first_positive_u32(&[
                m.get("context_window"),
                m.get("context_length"),
                m.get("max_model_len"),
            ])
            .is_none()
        });
        let served_ctx = if needs_props {
            self.fetch_props_context().await.unwrap_or(0)
        } else {
            0
        };

        for m in raw_models {
            let Some(id) = m.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) else {
                continue;
            };
            let ctx = first_positive_u32(&[
                m.get("context_window"),
                m.get("context_length"),
                m.get("max_model_len"),
                m.pointer("/meta/n_ctx_train"),
            ])
            .or((served_ctx > 0).then_some(served_ctx))
            .unwrap_or(DEFAULT_CONTEXT_WINDOW);

            let max_tokens = first_positive_u32(&[m.get("max_tokens")])
                .unwrap_or_else(|| DEFAULT_MAX_OUTPUT.min((ctx / 4).max(1024)));

            info.models.push(DiscoveredModel {
                id: id.to_string(),
                context_window: ctx,
                max_tokens,
            });
        }

        Ok(info)
    }

    async fn fetch_props_context(&self) -> Option<u32> {
        let resp = self
            .client
            .get(format!("{}/props", self.root_url))
            .timeout(Duration::from_secs(3))
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let body: Value = resp.json().await.ok()?;
        body.pointer("/default_generation_settings/n_ctx")
            .and_then(Value::as_u64)
            .and_then(|n| u32::try_from(n).ok())
            .filter(|&n| n > 0)
    }

    /// Cancels an in-flight request on Xyntetik Runner (`POST /v1/runner/requests/{id}/cancel`).
    pub async fn cancel_request(&self, request_id: &str) -> bool {
        let url = format!("{}/runner/requests/{request_id}/cancel", self.base_url);
        self.client
            .post(&url)
            .timeout(Duration::from_secs(3))
            .send()
            .await
            .map(|r| r.status().is_success())
            .unwrap_or(false)
    }

    /// Pins a static preamble (system message + tool definitions) in Xyntetik Runner's
    /// prefix cache (`POST /v1/runner/contexts`). Returns `Some(tokens)` on success,
    /// or `None` if unsupported (e.g. template folds system into user, or non-Runner server).
    pub async fn pin_context(
        &self,
        id: &str,
        system_msg: &ChatMessage,
        tools: &[ToolDefinition],
    ) -> Option<u64> {
        let url = format!("{}/runner/contexts", self.base_url);
        let mut body = json!({
            "id": id,
            "messages": [system_msg],
        });
        if !tools.is_empty() {
            if let Ok(t) = serde_json::to_value(tools) {
                body["tools"] = t;
            }
        }
        let resp = self
            .client
            .post(&url)
            .bearer_auth(&self.api_key)
            .timeout(Duration::from_secs(30))
            .json(&body)
            .send()
            .await
            .ok()?;
        if !resp.status().is_success() {
            return None;
        }
        let val: Value = resp.json().await.ok().unwrap_or(Value::Null);
        Some(val.get("tokens").and_then(Value::as_u64).unwrap_or(0))
    }

    /// Best-effort release of a pinned Runner context (`DELETE /v1/runner/contexts/{id}`).
    pub async fn unpin_context(&self, id: &str) {
        let url = format!("{}/runner/contexts/{id}", self.base_url);
        let _ = self
            .client
            .delete(&url)
            .bearer_auth(&self.api_key)
            .timeout(Duration::from_secs(2))
            .send()
            .await;
    }

    /// Streams a chat completion over SSE, emitting reasoning/content/tool deltas as they arrive.
    pub async fn stream_chat(
        &self,
        req: StreamRequest,
        tx: mpsc::UnboundedSender<StreamEvent>,
    ) -> Result<StreamCompletion> {
        self.stream_chat_continuation(req, tx, Vec::new()).await
    }

    /// Keep native Inkling tool continuations on the wire only. They are
    /// deliberately absent from ChatMessage, session logs and helper calls.
    pub(crate) async fn stream_chat_continuation(
        &self,
        req: StreamRequest,
        tx: mpsc::UnboundedSender<StreamEvent>,
        continuation: Vec<(usize, std::sync::Arc<str>)>,
    ) -> Result<StreamCompletion> {
        let original_len = req.messages.len();
        let input = req.messages.iter().rposition(ChatMessage::starts_input);
        // Preserve distinct user nodes in the DAG, including steers and recovery
        // notices, while presenting a single user turn to chat templates.
        let mut messages: Vec<ChatMessage> = Vec::with_capacity(req.messages.len());
        for mut message in req.messages {
            if let Some(label) = message.source_label() {
                message.content.get_or_insert_with(String::new).insert_str(0, &format!("[{label}]\n"));
            }
            message.origin = None;
            message.assignment_id = None;
            message.instruction = None;
            message.status = None;
            message.resolved_path = None;
            if let Some(last) = messages.last_mut().filter(|m| m.role == "user" && message.role == "user") {
                let content = last.content.get_or_insert_with(String::new);
                content.push_str("\n\n");
                content.push_str(message.content.as_deref().unwrap_or_default());
            } else {
                messages.push(message);
            }
        }
        let mut body = json!({
            "model": req.model,
            "messages": messages,
            "stream": true,
            "stream_options": { "include_usage": true },
            "max_tokens": req.max_tokens,
        });

        if !continuation.is_empty() {
            // Only replay the current user turn. All merged user nodes
            // precede these indices, even after a queued steering message.
            let merged = original_len - messages.len();
            for (original, text) in continuation {
                if input.is_some_and(|start| original > start)
                    && let Some(i) = original.checked_sub(merged)
                    && messages.get(i).is_some_and(|m| m.tool_calls.is_some())
                {
                    body["messages"][i]["reasoning_content"] = json!(text.as_ref());
                }
            }
        }
        if !req.tools.is_empty() {
            body["tools"] = serde_json::to_value(&req.tools)?;
            body["tool_choice"] = json!("auto");
        }
        if let Some(t) = req.temperature {
            body["temperature"] = json!(t);
        }
        if let Some(rf) = &req.response_format {
            body["response_format"] = rf.clone();
        }
        if let Some(effort) = &req.reasoning_effort {
            body["reasoning_effort"] = json!(effort);
        }
        if let Some(enable) = req.enable_thinking {
            if req.is_runner {
                body["enable_thinking"] = json!(enable);
            } else {
                body["chat_template_kwargs"] = json!({ "enable_thinking": enable });
            }
        }
        if req.is_runner {
            if let Some(budget) = req.reasoning_budget {
                body["reasoning_budget"] = json!(budget);
            }
            if req.loop_guard {
                body["loop_guard"] = json!(true);
            }
            if let Some(cid) = &req.context_id {
                body["context_id"] = json!(cid);
            }
        }

        let url = format!("{}/chat/completions", self.base_url);
        let max_retries = self.retry_config.max_retries;
        let idle_timeout = self.retry_config.idle_timeout();

        let mut attempt: u32 = 0;
        loop {
            let send_fut = self
                .client
                .post(&url)
                .bearer_auth(&self.api_key)
                .header("X-Request-Id", &req.request_id)
                .json(&body)
                .send();

            let send_res = match idle_timeout {
                Some(dur) => match tokio::time::timeout(dur, send_fut).await {
                    Ok(r) => Ok(r),
                    Err(_) => Err(anyhow!(
                        "SSE stream stalled waiting for response headers (idle timeout after {}ms)",
                        dur.as_millis()
                    )),
                },
                None => Ok(send_fut.await),
            };

            let resp = match send_res {
                Ok(Ok(r)) => r,
                Ok(Err(e)) => {
                    let retryable = is_retryable_reqwest_error(&e);
                    if retryable && attempt < max_retries {
                        let delay = self.retry_config.backoff_delay(attempt);
                        attempt += 1;
                        let _ = tx.send(StreamEvent::RetryNotice {
                            attempt,
                            max_retries,
                            delay_ms: delay.as_millis() as u64,
                            reason: e.to_string(),
                        });
                        tokio::time::sleep(delay).await;
                        continue;
                    }
                    return Err(e).with_context(|| format!("POST {url} failed"));
                }
                Err(timeout_err) => {
                    if attempt < max_retries {
                        let delay = self.retry_config.backoff_delay(attempt);
                        attempt += 1;
                        let _ = tx.send(StreamEvent::RetryNotice {
                            attempt,
                            max_retries,
                            delay_ms: delay.as_millis() as u64,
                            reason: timeout_err.to_string(),
                        });
                        tokio::time::sleep(delay).await;
                        continue;
                    }
                    return Err(timeout_err);
                }
            };

            if !resp.status().is_success() {
                let status = resp.status();
                let retry_after = parse_retry_after_header(resp.headers());
                let err_body = match idle_timeout {
                    Some(dur) => match tokio::time::timeout(dur, resp.text()).await {
                        Ok(Ok(s)) => s,
                        Ok(Err(_)) => String::new(),
                        Err(_) => {
                            format!("<error body timed out after {}ms>", dur.as_millis())
                        }
                    },
                    None => resp.text().await.unwrap_or_default(),
                };
                // Runner refuses this option before generation on models with no
                // reasoning channel. Try once without it. Never widen the guard
                // to visible output or replay a stream that has begun.
                if status == reqwest::StatusCode::BAD_REQUEST
                    && req.is_runner
                    && body.get("loop_guard").is_some()
                    && let Ok(error) = serde_json::from_str::<Value>(&err_body)
                    && error["error"]["code"] == "unsupported_parameter"
                    && error["error"]["param"] == "loop_guard"
                    && error["error"]["message"].as_str().is_some_and(|message| {
                        message.starts_with(
                            "loop_guard watches the reasoning channel; this model declares none.",
                        )
                    })
                {
                    body.as_object_mut().unwrap().remove("loop_guard");
                    continue;
                }
                let retryable = status.is_server_error()
                    || status == reqwest::StatusCode::TOO_MANY_REQUESTS
                    || status == reqwest::StatusCode::REQUEST_TIMEOUT;
                if retryable && attempt < max_retries {
                    let delay = retry_after
                        .unwrap_or_else(|| self.retry_config.backoff_delay(attempt));
                    attempt += 1;
                    let _ = tx.send(StreamEvent::RetryNotice {
                        attempt,
                        max_retries,
                        delay_ms: delay.as_millis() as u64,
                        reason: format!("Server returned {status}"),
                    });
                    tokio::time::sleep(delay).await;
                    continue;
                }
                return Err(anyhow!("Server returned {status}: {err_body}"));
            }

            let mut stream = resp.bytes_stream();
            let mut line_buf = Vec::new();
            let mut demux = ThinkDemuxer::default();
            let mut completion = StreamCompletion::default();
            let mut pending_tools: BTreeMap<usize, ToolCallBuilder> = BTreeMap::new();
            let mut emitted_any = false;
            let mut saw_done = false;
            let mut retry_stream_err: Option<anyhow::Error> = None;

            loop {
                let next_chunk = match idle_timeout {
                    Some(dur) => match tokio::time::timeout(dur, stream.next()).await {
                        Ok(opt) => Ok(opt),
                        Err(_) => Err(anyhow!(
                            "SSE stream stalled (idle timeout after {}ms)",
                            dur.as_millis()
                        )),
                    },
                    None => Ok(stream.next().await),
                };

                let Some(chunk_res) = (match next_chunk {
                    Ok(opt) => opt,
                    Err(timeout_err) => {
                        if !emitted_any && attempt < max_retries {
                            retry_stream_err = Some(timeout_err);
                            break;
                        }
                        return Err(timeout_err);
                    }
                }) else {
                    break;
                };

                let bytes = match chunk_res {
                    Ok(b) => b,
                    Err(e) => {
                        if !emitted_any && is_retryable_reqwest_error(&e) && attempt < max_retries {
                            retry_stream_err = Some(anyhow!("Error reading SSE stream: {e}"));
                            break;
                        }
                        return Err(e).context("Error reading SSE stream");
                    }
                };

                line_buf.extend_from_slice(&bytes);
                let mut consumed = 0;
                for raw_line in line_buf.split_inclusive(|&byte| byte == b'\n') {
                    if raw_line.last() != Some(&b'\n') {
                        break;
                    }
                    consumed += raw_line.len();
                    let before_len = completion.content.len()
                        + completion.reasoning.len()
                        + pending_tools.len();
                    saw_done |= process_sse_line(
                        std::str::from_utf8(raw_line).context("Invalid UTF-8 in SSE stream")?,
                        &mut demux,
                        &mut completion,
                        &mut pending_tools,
                        &tx,
                    )?;
                    let after_len = completion.content.len()
                        + completion.reasoning.len()
                        + pending_tools.len();
                    if after_len > before_len {
                        emitted_any = true;
                    }
                }
                line_buf.drain(..consumed);
            }

            if let Some(err) = retry_stream_err {
                let delay = self.retry_config.backoff_delay(attempt);
                attempt += 1;
                let _ = tx.send(StreamEvent::RetryNotice {
                    attempt,
                    max_retries,
                    delay_ms: delay.as_millis() as u64,
                    reason: err.to_string(),
                });
                tokio::time::sleep(delay).await;
                continue;
            }

            if !line_buf.is_empty() {
                saw_done |= process_sse_line(
                    std::str::from_utf8(&line_buf).context("Invalid UTF-8 in SSE stream")?,
                    &mut demux,
                    &mut completion,
                    &mut pending_tools,
                    &tx,
                )?;
            }
            if completion.finish_reason.is_none() && !(saw_done && pending_tools.is_empty()) {
                return Err(anyhow!("SSE stream ended before a completion finish reason"));
            }

            let (rem_r, rem_v) = demux.flush();
            if !rem_r.is_empty() {
                completion.reasoning.push_str(&rem_r);
                let _ = tx.send(StreamEvent::ReasoningDelta(rem_r));
            }
            if !rem_v.is_empty() {
                completion.content.push_str(&rem_v);
                let _ = tx.send(StreamEvent::ContentDelta(rem_v));
            }

            completion.tool_calls = pending_tools
                .into_values()
                .filter_map(ToolCallBuilder::build)
                .collect();

            let _ = tx.send(StreamEvent::Finished(completion.clone()));
            return Ok(completion);
        }
    }
}

fn is_retryable_reqwest_error(err: &reqwest::Error) -> bool {
    err.is_connect() || err.is_timeout() || err.is_request() || err.is_body()
}

fn parse_retry_after_header(headers: &reqwest::header::HeaderMap) -> Option<Duration> {
    let raw = headers.get("retry-after")?.to_str().ok()?.trim();
    let secs: u64 = raw.parse().ok()?;
    Some(Duration::from_secs(secs.min(60)))
}

#[derive(Default)]
struct ToolCallBuilder {
    id: String,
    name: String,
    arguments: String,
    announced: bool,
}

impl ToolCallBuilder {
    fn build(self) -> Option<ToolCall> {
        if self.name.is_empty() {
            return None;
        }
        let id = if self.id.is_empty() {
            format!("call_{}", uuid::Uuid::new_v4().simple())
        } else {
            self.id
        };
        let arguments = if self.arguments.trim().is_empty() {
            "{}".to_string()
        } else {
            self.arguments
        };
        Some(ToolCall {
            id,
            call_type: "function".to_string(),
            function: ToolCallFunction {
                name: self.name,
                arguments,
            },
        })
    }
}

fn process_sse_line(
    line: &str,
    demux: &mut ThinkDemuxer,
    completion: &mut StreamCompletion,
    pending_tools: &mut BTreeMap<usize, ToolCallBuilder>,
    tx: &mpsc::UnboundedSender<StreamEvent>,
) -> Result<bool> {
    let trimmed = line.trim();
    if trimmed.is_empty() || trimmed.starts_with(':') {
        return Ok(false);
    }
    let Some(data) = trimmed.strip_prefix("data:").map(str::trim) else {
        return Ok(false);
    };
    if data == "[DONE]" {
        return Ok(true);
    }

    let val: Value = serde_json::from_str(data).context("Invalid JSON in SSE stream")?;
    if let Some(error) = val.get("error").filter(|error| !error.is_null()) {
        return Err(anyhow!("Completion stream reported an error: {error}"));
    }

    if let Some(usage_val) = val.get("usage").filter(|v| !v.is_null()) {
        if let Ok(u) = serde_json::from_value::<Usage>(usage_val.clone()) {
            completion.usage = Some(u);
        }
        completion.usage_raw = Some(usage_val.clone());
    }
    if let Some(tel_val) = val.get("runner_telemetry").filter(|v| !v.is_null()) {
        if let Ok(t) = serde_json::from_value::<RunnerTelemetry>(tel_val.clone()) {
            completion.telemetry = Some(t);
        }
        completion.telemetry_raw = Some(tel_val.clone());
    }

    let Some(choice) = val
        .get("choices")
        .and_then(Value::as_array)
        .and_then(|arr| arr.first())
    else {
        return Ok(false);
    };

    if let Some(fr) = choice.get("finish_reason").and_then(Value::as_str) {
        completion.finish_reason = Some(fr.to_string());
    }

    let Some(delta) = choice.get("delta") else {
        return Ok(false);
    };

    // Runner & vLLM structured reasoning fields.
    if let Some(r_str) = delta
        .get("reasoning_content")
        .or_else(|| delta.get("reasoning"))
        .or_else(|| delta.get("thinking"))
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        completion.reasoning.push_str(r_str);
        let _ = tx.send(StreamEvent::ReasoningDelta(r_str.to_string()));
    }

    // Content (passed through ThinkDemuxer to also encapsulate inline `<think>...</think>`).
    if let Some(c_str) = delta
        .get("content")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
    {
        let (r_part, v_part) = demux.push(c_str);
        if !r_part.is_empty() {
            completion.reasoning.push_str(&r_part);
            let _ = tx.send(StreamEvent::ReasoningDelta(r_part));
        }
        if !v_part.is_empty() {
            completion.content.push_str(&v_part);
            let _ = tx.send(StreamEvent::ContentDelta(v_part));
        }
    }

    // Incremental tool call assembly.
    if let Some(tcs) = delta.get("tool_calls").and_then(Value::as_array) {
        for (pos, tc) in tcs.iter().enumerate() {
            let idx = tc
                .get("index")
                .and_then(Value::as_u64)
                .map(|n| n as usize)
                .unwrap_or(pos);
            let entry = pending_tools.entry(idx).or_default();
            if let Some(id) = tc.get("id").and_then(Value::as_str) {
                if !id.is_empty() {
                    entry.id = id.to_string();
                }
            }
            if let Some(func) = tc.get("function") {
                if let Some(name) = func.get("name").and_then(Value::as_str) {
                    entry.name.push_str(name);
                    if !entry.announced && !entry.name.is_empty() {
                        entry.announced = true;
                        let _ = tx.send(StreamEvent::ToolCallStarted {
                            name: entry.name.clone(),
                        });
                    }
                }
                if let Some(args) = func.get("arguments").and_then(Value::as_str) {
                    entry.arguments.push_str(args);
                }
            }
        }
    }
    Ok(false)
}

fn first_positive_u32(values: &[Option<&Value>]) -> Option<u32> {
    for v in values.iter().flatten() {
        if let Some(n) = v.as_u64().and_then(|n| u32::try_from(n).ok()) {
            if n > 0 {
                return Some(n);
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    #[test]
    fn missing_tool_call_ids_are_unique_across_completions() {
        let tool_call = || ToolCallBuilder {
            name: "read".to_string(),
            ..ToolCallBuilder::default()
        };
        let first = tool_call().build().unwrap();
        let second = tool_call().build().unwrap();
        assert_ne!(first.id, second.id);
        let explicit = ToolCallBuilder {
            id: "provider-id".to_string(),
            ..tool_call()
        };
        assert_eq!(explicit.build().unwrap().id, "provider-id");
    }

    #[test]
    fn think_demuxer_handles_split_tags_across_chunks() {
        let mut d = ThinkDemuxer::default();
        let chunks = ["<thi", "nk>step 1 ", "step 2</th", "ink>Final ", "answer"];
        let mut r_all = String::new();
        let mut v_all = String::new();
        for c in chunks {
            let (r, v) = d.push(c);
            r_all.push_str(&r);
            v_all.push_str(&v);
        }
        let (r, v) = d.flush();
        r_all.push_str(&r);
        v_all.push_str(&v);

        assert_eq!(r_all, "step 1 step 2");
        assert_eq!(v_all, "Final answer");
    }

    #[test]
    fn in_band_stream_error_is_reported() {
        let (events, _) = mpsc::unbounded_channel();
        let err = process_sse_line(
            r#"data: {"error":{"message":"fixture inference failed"}}"#,
            &mut ThinkDemuxer::default(),
            &mut StreamCompletion::default(),
            &mut BTreeMap::new(),
            &events,
        ).unwrap_err();
        assert!(err.to_string().contains("fixture inference failed"));
    }

    #[tokio::test]
    async fn streams_reasoning_tool_calls_and_runner_telemetry() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = vec![0u8; 8192];
            let _ = sock.read(&mut buf).await.unwrap();

            let sse = concat!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n",
                "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Let me check \"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"Cargo.toml.\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"Reading café.\"}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\"}}]}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"\\\"Cargo.toml\\\"}\"}}]}}]}\n\n",
                "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":512,\"completion_tokens\":48,\"total_tokens\":560,\"prompt_tokens_details\":{\"cached_tokens\":400}},\"runner_telemetry\":{\"prompt_cached_tokens\":400,\"prompt_eval_tokens\":112,\"generation_seconds\":0.8,\"generation_tok_s\":60.0,\"prompt_reuse\":\"extended\",\"timing\":{\"prefill_seconds\":0.2,\"prefill_tokens\":112,\"prefill_tok_s\":560.0,\"first_visible_seconds\":0.3}}}\n\n",
                "data: [DONE]\n\n"
            );
            let split = sse.find('é').unwrap() + 1;
            let (first, rest) = sse.as_bytes().split_at(split);
            sock.write_all(first).await.unwrap();
            tokio::time::sleep(Duration::from_millis(25)).await;
            sock.write_all(rest).await.unwrap();
        });

        let client = RunnerClient::new(format!("http://{addr}/v1"), "runner");
        let (tx, mut rx) = mpsc::unbounded_channel();
        let res = client
            .stream_chat(
                StreamRequest {
                    request_id: "req-1".into(),
                    model: "kvist-14b".into(),
                    messages: vec![ChatMessage::user("hi")],
                    tools: vec![],
                    max_tokens: 512,
                    temperature: None,
                    reasoning_budget: Some(1024),
                    reasoning_effort: None,
                    enable_thinking: None,
                    loop_guard: true,
                    is_runner: true,
                    context_id: None,
                    response_format: None,
                },
                tx,
            )
            .await
            .unwrap();

        server.await.unwrap();
        assert_eq!(res.reasoning, "Let me check Cargo.toml.");
        assert_eq!(res.content, "Reading café.");
        assert_eq!(res.tool_calls.len(), 1);
        assert_eq!(res.tool_calls[0].function.name, "read");
        assert_eq!(
            res.tool_calls[0].function.arguments,
            "{\"path\":\"Cargo.toml\"}"
        );
        assert_eq!(res.usage.as_ref().unwrap().completion_tokens, 48);
        assert_eq!(
            res.telemetry.as_ref().unwrap().prompt_reuse.as_deref(),
            Some("extended")
        );

        let mut saw_reasoning = false;
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, StreamEvent::ReasoningDelta(_)) {
                saw_reasoning = true;
            }
        }
        assert!(saw_reasoning);
    }

    #[tokio::test]
    async fn retries_503_and_connection_drop_with_backoff_and_does_not_retry_400() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicUsize, Ordering};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_srv = hits.clone();

        let server = tokio::spawn(async move {
            for _ in 0..4 {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let mut buf = vec![0u8; 4096];
                let _ = sock.read(&mut buf).await;
                let idx = hits_srv.fetch_add(1, Ordering::SeqCst);
                match idx {
                    0 => {
                        let _ = sock
                            .write_all(b"HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbusy")
                            .await;
                    }
                    1 => {
                        // Drop TCP socket abruptly before writing headers (simulates Runner restart).
                        drop(sock);
                    }
                    2 => {
                        let sse = "data: {\"choices\":[{\"delta\":{\"content\":\"recovered\"}}]}\n\ndata: [DONE]\n\n";
                        let resp = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                            sse.len(),
                            sse
                        );
                        let _ = sock.write_all(resp.as_bytes()).await;
                    }
                    _ => {
                        let _ = sock
                            .write_all(b"HTTP/1.1 400 Bad Request\r\nContent-Length: 3\r\nConnection: close\r\n\r\nbad")
                            .await;
                    }
                }
            }
        });

        let cfg = HttpRetryConfig {
            max_retries: 3,
            base_delay_ms: 15,
            idle_timeout_ms: 2_000,
        };
        assert_eq!(cfg.backoff_delay(0), Duration::from_millis(15));
        assert_eq!(cfg.backoff_delay(1), Duration::from_millis(30));
        assert_eq!(cfg.backoff_delay(2), Duration::from_millis(60));

        let client = RunnerClient::with_retry_config(format!("http://{addr}/v1"), "k", cfg);
        let mk_req = || StreamRequest {
            request_id: "r1".into(),
            model: "m".into(),
            messages: vec![ChatMessage::user("hi")],
            tools: vec![],
            max_tokens: 64,
            temperature: None,
            reasoning_budget: None,
            reasoning_effort: None,
            enable_thinking: None,
            loop_guard: false,
            is_runner: true,
            context_id: None,
            response_format: None,
        };

        let (tx, mut rx) = mpsc::unbounded_channel();
        let res = client.stream_chat(mk_req(), tx).await.unwrap();
        assert_eq!(res.content, "recovered");
        assert_eq!(hits.load(Ordering::SeqCst), 3);

        let mut retry_notices = 0usize;
        while let Ok(ev) = rx.try_recv() {
            if matches!(ev, StreamEvent::RetryNotice { .. }) {
                retry_notices += 1;
            }
        }
        assert_eq!(retry_notices, 2);

        // 400 Bad Request must fail immediately on first attempt without retrying.
        let (tx2, _rx2) = mpsc::unbounded_channel();
        let err = client.stream_chat(mk_req(), tx2).await.unwrap_err();
        assert!(err.to_string().contains("400"));
        assert_eq!(hits.load(Ordering::SeqCst), 4);

        server.await.unwrap();
    }

    #[tokio::test]
    async fn stalled_sse_stream_times_out_after_idle_timeout() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let mut buf = vec![0u8; 4096];
            let _ = sock.read(&mut buf).await;
            let partial = concat!(
                "HTTP/1.1 200 OK\r\n",
                "Content-Type: text/event-stream\r\n",
                "Transfer-Encoding: chunked\r\n\r\n",
                "3d\r\n",
                "data: {\"choices\":[{\"delta\":{\"content\":\"partial \"}}]}\n\n\r\n"
            );
            let _ = sock.write_all(partial.as_bytes()).await;
            // Hold connection open without sending further chunks to simulate a stalled stream.
            tokio::time::sleep(Duration::from_secs(5)).await;
        });

        let client = RunnerClient::with_retry_config(
            format!("http://{addr}/v1"),
            "k",
            HttpRetryConfig {
                max_retries: 2,
                base_delay_ms: 10,
                idle_timeout_ms: 120,
            },
        );
        let (tx, mut rx) = mpsc::unbounded_channel();
        let t0 = std::time::Instant::now();
        let err = client
            .stream_chat(
                StreamRequest {
                    request_id: "stall-1".into(),
                    model: "m".into(),
                    messages: vec![ChatMessage::user("hi")],
                    tools: vec![],
                    max_tokens: 64,
                    temperature: None,
                    reasoning_budget: None,
                    reasoning_effort: None,
                    enable_thinking: None,
                    loop_guard: false,
                    is_runner: true,
                    context_id: None,
                    response_format: None,
                },
                tx,
            )
            .await
            .unwrap_err();
        assert!(t0.elapsed() < Duration::from_secs(2));
        assert!(err.to_string().contains("idle timeout"));

        // Mid-stream stall must NOT retry or emit duplicate RetryNotice events.
        let mut content_events = 0usize;
        let mut retry_events = 0usize;
        while let Ok(ev) = rx.try_recv() {
            match ev {
                StreamEvent::ContentDelta(_) => content_events += 1,
                StreamEvent::RetryNotice { .. } => retry_events += 1,
                _ => {}
            }
        }
        assert_eq!(content_events, 1);
        assert_eq!(retry_events, 0);
        server.abort();
    }

    #[tokio::test]
    async fn transient_http_error_with_stalled_body_respects_idle_timeout_and_retries() {
        use std::sync::Arc;
        use std::sync::atomic::{AtomicUsize, Ordering};
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        use tokio::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let hits = Arc::new(AtomicUsize::new(0));
        let hits_srv = hits.clone();

        let server = tokio::spawn(async move {
            for _ in 0..2 {
                let Ok((mut sock, _)) = listener.accept().await else {
                    break;
                };
                let mut buf = vec![0u8; 4096];
                let _ = sock.read(&mut buf).await;
                let n = hits_srv.fetch_add(1, Ordering::SeqCst);
                if n == 0 {
                    // Send 503 headers promising a 1000-byte body, then stall without sending it.
                    let hdr = "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 1000\r\n\r\n";
                    let _ = sock.write_all(hdr.as_bytes()).await;
                    tokio::spawn(async move {
                        let _keep = sock;
                        tokio::time::sleep(Duration::from_secs(5)).await;
                    });
                } else {
                    let sse = concat!(
                        "data: {\"choices\":[{\"delta\":{\"content\":\"recovered\"}}]}\n\n",
                        "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n",
                        "data: [DONE]\n\n"
                    );
                    let resp = format!(
                        "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                        sse.len(),
                        sse
                    );
                    let _ = sock.write_all(resp.as_bytes()).await;
                }
            }
        });

        let client = RunnerClient::with_retry_config(
            format!("http://{addr}/v1"),
            "k",
            HttpRetryConfig {
                max_retries: 1,
                base_delay_ms: 10,
                idle_timeout_ms: 100,
            },
        );
        let (tx, _rx) = mpsc::unbounded_channel();
        let t0 = std::time::Instant::now();
        let comp = client
            .stream_chat(
                StreamRequest {
                    request_id: "err-stall-1".into(),
                    model: "m".into(),
                    messages: vec![ChatMessage::user("hi")],
                    tools: vec![],
                    max_tokens: 64,
                    temperature: None,
                    reasoning_budget: None,
                    reasoning_effort: None,
                    enable_thinking: None,
                    loop_guard: false,
                    is_runner: true,
                    context_id: None,
                    response_format: None,
                },
                tx,
            )
            .await
            .unwrap();
        assert!(t0.elapsed() < Duration::from_secs(2));
        assert_eq!(comp.content, "recovered");
        assert_eq!(hits.load(Ordering::SeqCst), 2);
        server.abort();
    }
}
