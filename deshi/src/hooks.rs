use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncRead, AsyncReadExt, AsyncWriteExt};

use crate::jobs::{ShellProcessGroup, shell_process};

const MAX_HOOK_OUTPUT_BYTES: u64 = 64 * 1024;

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct HooksConfig {
    #[serde(default, alias = "PreToolUse")]
    pub pre_tool_use: Vec<HookRule>,
    #[serde(default, alias = "PostToolUse")]
    pub post_tool_use: Vec<HookRule>,
    #[serde(default, alias = "SessionStart")]
    pub session_start: Vec<HookRule>,
    #[serde(default, alias = "UserPromptSubmit")]
    pub user_prompt_submit: Vec<HookRule>,
    #[serde(default, alias = "Stop")]
    pub stop: Vec<HookRule>,
    #[serde(default, alias = "PreCompact")]
    pub pre_compact: Vec<HookRule>,
    #[serde(default, alias = "Notification")]
    pub notification: Vec<HookRule>,
    /// Non-fatal parse/read warnings collected while loading hook config files.
    #[serde(skip)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum HookDialect {
    Claude,
    Codex,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct HookRule {
    /// Tool name or "*" wildcard (e.g. "bash", "edit", "*").
    #[serde(default = "default_star")]
    pub tool: String,
    /// Shell command executed via `sh -c`; receives JSON event on stdin.
    pub command: String,
    /// Optional timeout in seconds (default 15).
    #[serde(default = "default_timeout")]
    pub timeout_secs: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dialect: Option<HookDialect>,
}

fn default_star() -> String {
    "*".to_string()
}

fn default_timeout() -> u64 {
    15
}

#[derive(Debug, Clone)]
pub struct HookOutcome {
    pub allowed: bool,
    pub requires_confirmation: bool,
    pub message: Option<String>,
}

#[derive(Debug, Clone)]
pub struct PromptHookOutcome {
    pub allowed: bool,
    pub block_reason: Option<String>,
    pub additional_context: Vec<String>,
}

#[derive(Debug, Clone)]
pub struct StopHookOutcome {
    pub should_continue: bool,
    pub reason: Option<String>,
}

impl HooksConfig {
    /// Loads and merges hooks from `~/.dojo/deshi.json`, `<cwd>/.dojo/deshi.json`
    /// (with fallback to legacy `harness.json`), and an optional explicit `--hooks-config` path.
    pub fn load(cwd: &Path, explicit: Option<&Path>) -> Self {
        Self::load_with_trust(cwd, explicit, true)
    }

    /// Loads global hooks and optionally project-local hooks (only when `include_project` is true).
    pub fn load_with_trust(cwd: &Path, explicit: Option<&Path>, include_project: bool) -> Self {
        let mut merged = Self::default();
        let mut paths: Vec<PathBuf> = Vec::new();
        if let Some(home) = dirs::home_dir() {
            paths.push(home.join(".dojo").join("harness.json"));
            paths.push(home.join(".dojo").join("deshi.json"));
        }
        if include_project {
            if let Some(home) = dirs::home_dir() {
                paths.extend(crate::import_config::ConfigSource::ALL.map(|source| source.path(&home, cwd)));
            }
            paths.push(cwd.join(".dojo").join("harness.json"));
            paths.push(cwd.join(".dojo").join("deshi.json"));
        }
        if let Some(p) = explicit {
            paths.push(p.to_path_buf());
        }

        for path in paths {
            if !path.exists() {
                continue;
            }
            match fs::read_to_string(&path) {
                Ok(raw) => match serde_json::from_str::<HooksConfig>(&raw) {
                    Ok(cfg) => {
                        merged.pre_tool_use.extend(cfg.pre_tool_use);
                        merged.post_tool_use.extend(cfg.post_tool_use);
                        merged.session_start.extend(cfg.session_start);
                        merged.user_prompt_submit.extend(cfg.user_prompt_submit);
                        merged.stop.extend(cfg.stop);
                        merged.pre_compact.extend(cfg.pre_compact);
                        merged.notification.extend(cfg.notification);
                    }
                    Err(e) => {
                        merged.warnings.push(format!(
                            "Invalid hooks config {}: {e}",
                            path.display()
                        ));
                    }
                },
                Err(e) => {
                    merged.warnings.push(format!(
                        "Failed to read hooks config {}: {e}",
                        path.display()
                    ));
                }
            }
        }
        merged
    }

    pub fn total_rules(&self) -> usize {
        self.pre_tool_use.len()
            + self.post_tool_use.len()
            + self.session_start.len()
            + self.user_prompt_submit.len()
            + self.stop.len()
            + self.pre_compact.len()
            + self.notification.len()
    }

    pub fn is_empty(&self) -> bool {
        self.total_rules() == 0
    }

    pub async fn run_pre_tool_use(
        &self,
        cwd: &Path,
        tool: &str,
        args: &Value,
    ) -> HookOutcome {
        let payload = json!({
            "event": "PreToolUse",
            "tool": tool,
            "args": args,
            "cwd": cwd.display().to_string(),
        });

        let mut requires_confirmation = false;
        for rule in &self.pre_tool_use {
            if !rule.matches(tool) {
                continue;
            }
            match run_hook_command(cwd, rule, &payload).await {
                Ok((0, out)) => {
                    if rule.dialect.is_some() {
                        requires_confirmation |= serde_json::from_str::<Value>(&out)
                            .ok()
                            .and_then(|value| {
                                value.pointer("/hookSpecificOutput/permissionDecision")
                                    .map(|decision| decision == "ask")
                            })
                            .unwrap_or(false);
                    }
                }
                Ok((code, out)) => {
                    let msg = if out.trim().is_empty() {
                        format!("blocked by PreToolUse hook `{}` (exit {code})", rule.command)
                    } else {
                        format!("blocked by PreToolUse hook: {}", out.trim())
                    };
                    return HookOutcome {
                        allowed: false,
                        requires_confirmation: false,
                        message: Some(msg),
                    };
                }
                Err(err) => {
                    return HookOutcome {
                        allowed: false,
                        requires_confirmation: false,
                        message: Some(format!("PreToolUse hook failed: {err}")),
                    };
                }
            }
        }

        HookOutcome {
            allowed: true,
            requires_confirmation,
            message: None,
        }
    }

    pub async fn run_post_tool_use(
        &self,
        cwd: &Path,
        tool: &str,
        args: &Value,
        ok: bool,
        output: &str,
    ) -> Vec<String> {
        let payload = json!({
            "event": "PostToolUse",
            "tool": tool,
            "args": args,
            "cwd": cwd.display().to_string(),
            "ok": ok,
            "output": output.chars().take(4096).collect::<String>(),
        });

        let mut notes = Vec::new();
        for rule in &self.post_tool_use {
            if !rule.matches(tool) {
                continue;
            }
            match run_hook_command(cwd, rule, &payload).await {
                Ok((0, out)) => {
                    let trimmed = out.trim();
                    if !trimmed.is_empty() {
                        notes.push(trimmed.to_string());
                    }
                }
                Ok((code, out)) => {
                    let trimmed = out.trim();
                    if trimmed.is_empty() {
                        notes.push(format!("PostToolUse hook `{}` exited {code}", rule.command));
                    } else {
                        notes.push(format!("PostToolUse hook (exit {code}): {trimmed}"));
                    }
                }
                Err(err) => notes.push(format!("PostToolUse hook error: {err}")),
            }
        }
        notes
    }

    /// Runs `SessionStart` hooks. Hooks exiting 0 may return extra context (plain stdout or
    /// JSON `{"additionalContext": "..."}` / `{"context": "..."}`).
    pub async fn run_session_start(
        &self,
        cwd: &Path,
        session_id: &str,
        model: &str,
    ) -> Vec<String> {
        if self.session_start.is_empty() {
            return Vec::new();
        }
        let payload = json!({
            "event": "SessionStart",
            "session_id": session_id,
            "model": model,
            "cwd": cwd.display().to_string(),
        });
        let mut contexts = Vec::new();
        for rule in &self.session_start {
            if let Ok((0, out)) = run_hook_command(cwd, rule, &payload).await {
                if let Some(ctx) = extract_hook_context(&out) {
                    contexts.push(ctx);
                }
            }
        }
        contexts
    }

    /// Runs `UserPromptSubmit` hooks. Any hook exiting non-zero or returning JSON
    /// `{"decision":"block","reason":"..."}` blocks the prompt; exit-0 stdout or
    /// `additionalContext` appends context to the prompt.
    pub async fn run_user_prompt_submit(
        &self,
        cwd: &Path,
        session_id: &str,
        prompt: &str,
    ) -> PromptHookOutcome {
        if self.user_prompt_submit.is_empty() {
            return PromptHookOutcome {
                allowed: true,
                block_reason: None,
                additional_context: Vec::new(),
            };
        }
        let payload = json!({
            "event": "UserPromptSubmit",
            "session_id": session_id,
            "prompt": prompt,
            "cwd": cwd.display().to_string(),
        });
        let mut additional_context = Vec::new();
        for rule in &self.user_prompt_submit {
            match run_hook_command(cwd, rule, &payload).await {
                Ok((0, out)) => {
                    if let Ok(val) = serde_json::from_str::<Value>(out.trim()) {
                        let decision = val
                            .get("decision")
                            .and_then(Value::as_str)
                            .unwrap_or("");
                        if decision.eq_ignore_ascii_case("block") {
                            let reason = val
                                .get("reason")
                                .and_then(Value::as_str)
                                .unwrap_or("blocked by UserPromptSubmit hook")
                                .to_string();
                            return PromptHookOutcome {
                                allowed: false,
                                block_reason: Some(reason),
                                additional_context,
                            };
                        }
                    }
                    if let Some(ctx) = extract_hook_context(&out) {
                        additional_context.push(ctx);
                    }
                }
                Ok((code, out)) => {
                    let trimmed = out.trim();
                    let reason = if trimmed.is_empty() {
                        format!("blocked by UserPromptSubmit hook `{}` (exit {code})", rule.command)
                    } else {
                        format!("blocked by UserPromptSubmit hook: {trimmed}")
                    };
                    return PromptHookOutcome {
                        allowed: false,
                        block_reason: Some(reason),
                        additional_context,
                    };
                }
                Err(err) => {
                    return PromptHookOutcome {
                        allowed: false,
                        block_reason: Some(format!("UserPromptSubmit hook failed: {err}")),
                        additional_context,
                    };
                }
            }
        }
        PromptHookOutcome {
            allowed: true,
            block_reason: None,
            additional_context,
        }
    }

    /// Runs `Stop` hooks when the model finishes a turn. A hook exiting with code 2 or
    /// returning JSON `{"decision":"block","reason":"..."}` / `{"continue":true,"reason":"..."}`
    /// asks the agent to continue with the supplied instruction.
    pub async fn run_stop(
        &self,
        cwd: &Path,
        session_id: &str,
        last_assistant_message: &str,
        stop_hook_active: bool,
    ) -> StopHookOutcome {
        if self.stop.is_empty() {
            return StopHookOutcome {
                should_continue: false,
                reason: None,
            };
        }
        let payload = json!({
            "event": "Stop",
            "session_id": session_id,
            "last_assistant_message": last_assistant_message.chars().take(4096).collect::<String>(),
            "stop_hook_active": stop_hook_active,
            "cwd": cwd.display().to_string(),
        });
        for rule in &self.stop {
            match run_hook_command(cwd, rule, &payload).await {
                Ok((2, out)) => {
                    let trimmed = out.trim();
                    let reason = if trimmed.is_empty() {
                        "Stop hook requested continuation.".to_string()
                    } else {
                        trimmed.to_string()
                    };
                    return StopHookOutcome {
                        should_continue: true,
                        reason: Some(reason),
                    };
                }
                Ok((0, out)) => {
                    if let Ok(val) = serde_json::from_str::<Value>(out.trim()) {
                        let wants_continue = val
                            .get("decision")
                            .and_then(Value::as_str)
                            .map(|d| d.eq_ignore_ascii_case("block"))
                            .unwrap_or(false)
                            || val
                                .get("continue")
                                .and_then(Value::as_bool)
                                .unwrap_or(false);
                        if wants_continue {
                            let reason = val
                                .get("reason")
                                .and_then(Value::as_str)
                                .map(str::to_string)
                                .unwrap_or_else(|| "Stop hook requested continuation.".to_string());
                            return StopHookOutcome {
                                should_continue: true,
                                reason: Some(reason),
                            };
                        }
                    }
                }
                _ => {}
            }
        }
        StopHookOutcome {
            should_continue: false,
            reason: None,
        }
    }

    /// Runs `PreCompact` hooks immediately before LLM history compaction. Any returned
    /// context strings are passed as extra preservation instructions to compaction.
    pub async fn run_pre_compact(
        &self,
        cwd: &Path,
        session_id: &str,
        trigger: &str,
        message_count: usize,
        instructions: Option<&str>,
    ) -> Vec<String> {
        if self.pre_compact.is_empty() {
            return Vec::new();
        }
        let payload = json!({
            "event": "PreCompact",
            "session_id": session_id,
            "trigger": trigger,
            "message_count": message_count,
            "instructions": instructions,
            "cwd": cwd.display().to_string(),
        });
        let mut notes = Vec::new();
        for rule in &self.pre_compact {
            if let Ok((0, out)) = run_hook_command(cwd, rule, &payload).await {
                if let Some(ctx) = extract_hook_context(&out) {
                    notes.push(ctx);
                }
            }
        }
        notes
    }

    /// Runs `Notification` hooks (e.g. `permission_prompt`, `context_overflow`, `error`, `turn_complete`).
    pub async fn run_notification(
        &self,
        cwd: &Path,
        session_id: &str,
        kind: &str,
        message: &str,
    ) {
        if self.notification.is_empty() {
            return;
        }
        let payload = json!({
            "event": "Notification",
            "session_id": session_id,
            "kind": kind,
            "message": message,
            "cwd": cwd.display().to_string(),
        });
        for rule in &self.notification {
            let _ = run_hook_command(cwd, rule, &payload).await;
        }
    }
}

fn extract_hook_context(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
        if let Some(ctx) = val
            .get("additionalContext")
            .or_else(|| val.get("context"))
            .or_else(|| val.pointer("/hookSpecificOutput/additionalContext"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Some(ctx.to_string());
        }
        // If JSON object has no context field (e.g. {"decision":"allow"}), don't inject raw JSON.
        if val.is_object() {
            return None;
        }
    }
    Some(trimmed.to_string())
}

impl HookRule {
    fn matches(&self, tool: &str) -> bool {
        self.tool == "*" || self.tool.eq_ignore_ascii_case(tool)
    }
}

async fn run_hook_command(cwd: &Path, rule: &HookRule, payload: &Value) -> Result<(i32, String), String> {
    let mut command = shell_process(cwd);
    if rule.dialect == Some(HookDialect::Claude) {
        command.env("CLAUDE_PROJECT_DIR", cwd);
    }
    let mut child = command
        .arg("-c")
        .arg(&rule.command)
        .stdin(Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;

    let mut input = payload.clone();
    if let Some(dialect) = rule.dialect {
        input["hook_event_name"] = payload["event"].clone();
        if let Some(tool) = payload["tool"].as_str() {
            let name = match (dialect, tool) {
                (HookDialect::Claude, "bash") => "Bash",
                (HookDialect::Claude, "read") => "Read",
                (HookDialect::Claude, "write") => "Write",
                (HookDialect::Claude, "edit") => "Edit",
                (HookDialect::Claude, "grep") => "Grep",
                (HookDialect::Claude, "glob") => "Glob",
                (HookDialect::Codex, "bash") => "shell_command",
                _ => tool,
            };
            input["tool_name"] = json!(name);
            input["tool_input"] = payload["args"].clone();
            if let Some(path) = payload.pointer("/args/path") {
                input["tool_input"]["file_path"] = path.clone();
            }
            if let Some(output) = payload.get("output") {
                input["tool_response"] = output.clone();
            }
        }
    }

    let mut group = ShellProcessGroup::new(&child);
    let bytes = serde_json::to_vec(&input).map_err(|error| error.to_string())?;
    let mut stdin = child.stdin.take().expect("piped stdin");
    let stdout = child.stdout.take().expect("piped stdout");
    let stderr = child.stderr.take().expect("piped stderr");
    let exchange = async {
        let send = async move {
            // Hooks may legitimately exit without reading the whole event.
            let _ = stdin.write_all(&bytes).await;
            Ok(())
        };
        let (_, stdout, stderr) =
            tokio::try_join!(send, read_hook_output(stdout), read_hook_output(stderr))?;
        let status = child.wait().await.map_err(|error| error.to_string())?;
        Ok::<_, String>((status, stdout, stderr))
    };
    let timeout = Duration::from_secs(rule.timeout_secs.clamp(1, 120));
    let result = tokio::time::timeout(timeout, exchange)
        .await
        .map_err(|_| format!("timed out after {}s", timeout.as_secs()))
        .and_then(|result| result);
    let (status, stdout, stderr) = match result {
        Ok(output) => {
            group.disarm();
            output
        }
        Err(error) => {
            drop(group);
            let _ = child.start_kill();
            let _ = child.wait().await;
            return Err(error);
        }
    };

    let code = status.code().unwrap_or(-1);
    let imported_pre_tool = code == 0 && rule.dialect.is_some() && payload["event"] == "PreToolUse";
    if imported_pre_tool {
        if let Ok(value) = serde_json::from_slice::<Value>(&stdout)
            && (value
                .pointer("/hookSpecificOutput/permissionDecision")
                .and_then(Value::as_str)
                == Some("deny")
                || value.get("decision").and_then(Value::as_str) == Some("block"))
        {
            let reason = value
                .pointer("/hookSpecificOutput/permissionDecisionReason")
                .or_else(|| value.get("reason"))
                .and_then(Value::as_str)
                .unwrap_or("Imported PreToolUse hook denied the call.");
            return Ok((2, reason.to_string()));
        }
        return Ok((code, String::from_utf8_lossy(&stdout).into_owned()));
    }
    let mut text = String::from_utf8_lossy(&stdout).into_owned();
    let stderr = String::from_utf8_lossy(&stderr);
    if !stderr.is_empty() {
        if !text.is_empty() && !text.ends_with('\n') {
            text.push('\n');
        }
        text.push_str(&stderr);
    }
    Ok((code, text))
}

async fn read_hook_output(reader: impl AsyncRead + Unpin) -> Result<Vec<u8>, String> {
    let mut output = Vec::new();
    reader
        .take(MAX_HOOK_OUTPUT_BYTES + 1)
        .read_to_end(&mut output)
        .await
        .map_err(|error| error.to_string())?;
    if output.len() as u64 > MAX_HOOK_OUTPUT_BYTES {
        return Err(format!("hook output exceeds {MAX_HOOK_OUTPUT_BYTES} bytes"));
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[tokio::test]
    async fn hook_timeout_covers_stdin_and_cleans_up_children() {
        let dir = tempdir().unwrap();
        let rule = HookRule {
            tool: "*".into(),
            command: "(sleep 2; touch survived) & wait".into(),
            timeout_secs: 1,
            dialect: None,
        };
        let payload = json!({"prompt": "x".repeat(1024 * 1024)});
        let result = tokio::time::timeout(
            Duration::from_millis(1700),
            run_hook_command(dir.path(), &rule, &payload),
        )
        .await;
        assert_eq!(result.unwrap().unwrap_err(), "timed out after 1s");
        tokio::time::sleep(Duration::from_millis(1200)).await;
        assert!(!dir.path().join("survived").exists());
    }

    #[tokio::test]
    async fn oversized_hook_output_is_rejected() {
        let dir = tempdir().unwrap();
        let rule = HookRule {
            tool: "*".into(),
            command: format!("head -c {} /dev/zero", MAX_HOOK_OUTPUT_BYTES + 1),
            timeout_secs: 5,
            dialect: None,
        };
        let error = run_hook_command(dir.path(), &rule, &json!({})).await.unwrap_err();
        assert!(error.contains("hook output exceeds"));
    }

    #[tokio::test]
    async fn pre_tool_use_hook_can_block_and_post_tool_use_reports_notes() {
        let dir = tempdir().unwrap();
        let cfg = HooksConfig {
            pre_tool_use: vec![HookRule {
                tool: "bash".into(),
                command: "grep -q forbidden && { echo 'no forbidden cmds' >&2; exit 2; } || exit 0".into(),
                timeout_secs: 5,
                dialect: None,
            }],
            post_tool_use: vec![HookRule {
                tool: "edit".into(),
                command: "echo 'hook checked edit'".into(),
                timeout_secs: 5,
                dialect: None,
            }],
            ..Default::default()
        };

        let ok = cfg
            .run_pre_tool_use(dir.path(), "bash", &json!({"command": "echo hi"}))
            .await;
        assert!(ok.allowed);

        let blocked = cfg
            .run_pre_tool_use(dir.path(), "bash", &json!({"command": "run forbidden"}))
            .await;
        assert!(!blocked.allowed);
        assert!(blocked.message.unwrap().contains("no forbidden cmds"));

        let notes = cfg
            .run_post_tool_use(dir.path(), "edit", &json!({"path": "a.rs"}), true, "Edited")
            .await;
        assert_eq!(notes, vec!["hook checked edit"]);
    }

    #[tokio::test]
    async fn lifecycle_hooks_and_invalid_config_warning_work() {
        let dir = tempdir().unwrap();
        let bad_file = dir.path().join("broken-hooks.json");
        fs::write(&bad_file, "{ bad json").unwrap();
        let loaded = HooksConfig::load_with_trust(dir.path(), Some(&bad_file), false);
        assert!(
            loaded
                .warnings
                .iter()
                .any(|w| w.contains("Invalid hooks config")),
            "warnings: {:?}",
            loaded.warnings
        );

        let notif_marker = dir.path().join("notif.json");
        let cfg = HooksConfig {
            session_start: vec![HookRule {
                tool: "*".into(),
                command: r#"printf '{"additionalContext":"BOOT_CTX_42"}'"#.into(),
                timeout_secs: 5,
                dialect: None,
            }],
            user_prompt_submit: vec![HookRule {
                tool: "*".into(),
                command: r#"body=$(cat); case "$body" in *SECRET*) echo '{"decision":"block","reason":"no secrets"}' ;; *) echo 'PROMPT_NOTE_1' ;; esac"#.into(),
                timeout_secs: 5,
                dialect: None,
            }],
            stop: vec![HookRule {
                tool: "*".into(),
                command: r#"body=$(cat); case "$body" in *'"stop_hook_active":false'*) echo 'Run cargo test first' >&2; exit 2 ;; *) exit 0 ;; esac"#.into(),
                timeout_secs: 5,
                dialect: None,
            }],
            pre_compact: vec![HookRule {
                tool: "*".into(),
                command: "echo 'KEEP_API_CONTRACT'".into(),
                timeout_secs: 5,
                dialect: None,
            }],
            notification: vec![HookRule {
                tool: "*".into(),
                command: format!("cat > '{}'", notif_marker.display()),
                timeout_secs: 5,
                dialect: None,
            }],
            ..Default::default()
        };

        let start_ctx = cfg.run_session_start(dir.path(), "s1", "kvist").await;
        assert_eq!(start_ctx, vec!["BOOT_CTX_42"]);

        let allowed = cfg.run_user_prompt_submit(dir.path(), "s1", "hello").await;
        assert!(allowed.allowed);
        assert_eq!(allowed.additional_context, vec!["PROMPT_NOTE_1"]);

        let blocked = cfg
            .run_user_prompt_submit(dir.path(), "s1", "leak SECRET")
            .await;
        assert!(!blocked.allowed);
        assert_eq!(blocked.block_reason.as_deref(), Some("no secrets"));

        let stop1 = cfg.run_stop(dir.path(), "s1", "done", false).await;
        assert!(stop1.should_continue);
        assert!(stop1.reason.unwrap().contains("Run cargo test first"));

        let stop2 = cfg.run_stop(dir.path(), "s1", "done", true).await;
        assert!(!stop2.should_continue);

        let pre = cfg
            .run_pre_compact(dir.path(), "s1", "manual", 10, None)
            .await;
        assert_eq!(pre, vec!["KEEP_API_CONTRACT"]);

        cfg.run_notification(dir.path(), "s1", "permission_prompt", "bash")
            .await;
        let notif_raw = fs::read_to_string(&notif_marker).unwrap();
        assert!(notif_raw.contains("\"event\":\"Notification\""));
        assert!(notif_raw.contains("\"kind\":\"permission_prompt\""));
    }
}
