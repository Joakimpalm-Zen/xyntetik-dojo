//! Isolated side turns (`/btw` and `/advisor`) that stay out of main history.
//!
//! Both commands execute against a bounded, read-only snapshot of the conversation so far
//! with `context_id: None` (never touching the Runner's pinned main-conversation KV prefix)
//! and never appending to `Agent::messages` or `SessionStore`.

use crate::profiles::AgentProfile;
use crate::runner::{ChatMessage, ToolDefinition};
use crate::ui::Theme;
use anyhow::{Result, anyhow};

/// Default upper bound (in UTF-8 bytes) for conversation context passed into `/btw`.
pub const MAX_BTW_CONTEXT_BYTES: usize = 16 * 1024;
/// Default upper bound (in UTF-8 bytes) for conversation context passed into `/advisor`.
pub const MAX_ADVISOR_CONTEXT_BYTES: usize = 48 * 1024;
/// Default read-only tool-call step cap for `/btw`.
pub const BTW_MAX_STEPS: usize = 4;
/// Default read-only tool-call step cap for `/advisor`.
pub const ADVISOR_MAX_STEPS: usize = 6;
const MAX_SIDE_TURN_COMPLETION_TOKENS: u32 = 2048;
const MIN_USEFUL_SNAPSHOT_BYTES: usize = 128;
const PROMPT_SAFETY_MARGIN_TOKENS: u64 = 96;

/// Conservative token estimate (3 UTF-8 bytes per token) used to ensure side-turn
/// prompts and tool results never exceed a small model's context window.
pub fn conservative_text_tokens(text: &str) -> u64 {
    if text.is_empty() {
        0
    } else {
        (text.len() as u64).div_ceil(3)
    }
}

/// Conservative token estimate for serialized tool definitions.
pub fn estimate_tool_defs_tokens(tools: &[ToolDefinition]) -> u64 {
    if tools.is_empty() {
        return 0;
    }
    let bytes = serde_json::to_vec(tools).map(|v| v.len()).unwrap_or(0) as u64;
    bytes.div_ceil(3) + (tools.len() as u64) * 12
}

/// Conservative token estimate for an isolated side-turn message list.
pub fn estimate_side_messages_tokens(messages: &[ChatMessage]) -> u64 {
    messages
        .iter()
        .map(|m| {
            let mut tok = 8u64;
            if let Some(c) = m.content.as_deref() {
                tok += conservative_text_tokens(c);
            }
            if let Some(tcs) = &m.tool_calls {
                for tc in tcs {
                    tok += 12
                        + conservative_text_tokens(&tc.function.name)
                        + conservative_text_tokens(&tc.function.arguments);
                }
            }
            tok
        })
        .sum()
}

/// Context-window budget for a single isolated side turn, derived from the selected model's
/// context window, completion cap, system prompt, instructions, and advertised tool schemas.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SideTurnBudget {
    pub context_window: u32,
    pub completion_max_tokens: u32,
    pub tool_schema_tokens: u64,
    pub snapshot_max_bytes: usize,
}

impl SideTurnBudget {
    pub fn compute(
        kind: SideTurnKind,
        context_window: u32,
        model_max_tokens: u32,
        system_prompt: &str,
        tools: &[ToolDefinition],
        user_instructions: &str,
    ) -> Self {
        let ctx = context_window.max(1);
        // Never exceed the selected model's advertised max_tokens (hard cap).
        let completion_cap = (ctx / 4).max(1);
        let completion_max_tokens = model_max_tokens
            .max(1)
            .min(MAX_SIDE_TURN_COMPLETION_TOKENS)
            .min(completion_cap)
            .min(ctx.saturating_sub(1).max(1));

        let tool_schema_tokens = estimate_tool_defs_tokens(tools);
        let fixed_prompt_tokens = conservative_text_tokens(system_prompt)
            + conservative_text_tokens(user_instructions)
            + tool_schema_tokens
            + PROMPT_SAFETY_MARGIN_TOKENS;

        let prompt_budget = (ctx as u64).saturating_sub(completion_max_tokens as u64);
        let remaining_for_content = prompt_budget.saturating_sub(fixed_prompt_tokens);

        // When read-only tools are enabled, keep at least 1/3 of remaining content tokens
        // free for follow-up tool calls and tool outputs.
        let snapshot_tokens = if tools.is_empty() {
            remaining_for_content
        } else {
            (remaining_for_content * 2) / 3
        };

        let kind_cap = match kind {
            SideTurnKind::Btw => MAX_BTW_CONTEXT_BYTES,
            SideTurnKind::Advisor => MAX_ADVISOR_CONTEXT_BYTES,
        };
        let raw_bytes = (snapshot_tokens.saturating_mul(3))
            .min(kind_cap as u64) as usize;
        let snapshot_max_bytes = if raw_bytes < MIN_USEFUL_SNAPSHOT_BYTES {
            0
        } else {
            raw_bytes
        };

        Self {
            context_window: ctx,
            completion_max_tokens,
            tool_schema_tokens,
            snapshot_max_bytes,
        }
    }

    /// Estimated total tokens (messages + tool schemas + completion cap) for a candidate request.
    pub fn estimated_request_tokens(&self, messages: &[ChatMessage]) -> u64 {
        estimate_side_messages_tokens(messages)
            .saturating_add(self.tool_schema_tokens)
            .saturating_add(self.completion_max_tokens as u64)
    }

    /// Verifies that the assembled message list + tool schemas + completion cap fit within
    /// the selected model's context window.
    pub fn verify_fits(&self, messages: &[ChatMessage], kind: SideTurnKind, model: &str) -> Result<()> {
        let total = self.estimated_request_tokens(messages);
        if total <= self.context_window as u64 {
            Ok(())
        } else {
            Err(anyhow!(
                "/{} side turn exceeds model '{model}' context window (~{total} > {} tok); shorten the prompt/profile or use a larger model",
                kind.label(),
                self.context_window
            ))
        }
    }

    /// Strips any embedded `<conversation_snapshot>...</conversation_snapshot>` block from
    /// the initial user message (preserving the user's question/focus and all tool-call pairs)
    /// to reclaim prompt budget during multi-step tool follow-ups. Returns `true` if reduced.
    pub fn strip_snapshot_from_initial_user(messages: &mut [ChatMessage]) -> bool {
        let Some(user_msg) = messages.iter_mut().find(|m| m.role == "user") else {
            return false;
        };
        let Some(content) = user_msg.content.as_mut() else {
            return false;
        };
        let Some(start) = content.find("<conversation_snapshot>") else {
            return false;
        };
        let end_tag = "</conversation_snapshot>";
        let Some(rel_end) = content[start..].find(end_tag) else {
            return false;
        };
        let end = start + rel_end + end_tag.len();
        content.replace_range(
            start..end,
            "[conversation snapshot omitted to keep tool history within context budget]",
        );
        true
    }

    /// Remaining prompt token budget available for new messages (e.g. tool results).
    pub fn remaining_prompt_tokens(&self, current_messages: &[ChatMessage]) -> u64 {
        let prompt_limit = (self.context_window as u64)
            .saturating_sub(self.completion_max_tokens as u64)
            .saturating_sub(self.tool_schema_tokens)
            .saturating_sub(48);
        let used = estimate_side_messages_tokens(current_messages);
        prompt_limit.saturating_sub(used)
    }

    /// Bounds a single tool output so appending it stays within the selected model's
    /// remaining prompt budget (splitting remaining budget across `remaining_calls_in_batch`).
    pub fn bound_tool_output(
        &self,
        current_messages: &[ChatMessage],
        raw_output: &str,
        remaining_calls_in_batch: usize,
    ) -> String {
        let rem_tokens = self.remaining_prompt_tokens(current_messages);
        let divisor = remaining_calls_in_batch.max(1) as u64;
        let per_call_tokens = (rem_tokens / divisor).saturating_sub(12);
        let max_bytes = (per_call_tokens.saturating_mul(3)) as usize;
        if max_bytes == 0 {
            return "[tool output omitted: side-turn context budget exhausted]".to_string();
        }
        if raw_output.len() <= max_bytes {
            return raw_output.to_string();
        }
        let suffix = "\n...[truncated to fit side-turn context budget]";
        let keep = max_bytes.saturating_sub(suffix.len());
        if keep == 0 {
            return "[tool output omitted: side-turn context budget exhausted]".to_string();
        }
        let mut end = keep;
        while end > 0 && !raw_output.is_char_boundary(end) {
            end -= 1;
        }
        format!("{}{suffix}", &raw_output[..end])
    }
}

pub const BTW_SYSTEM_PROMPT: &str = "\
You are answering an isolated `/btw` side question for the user.\n\
This side turn is NOT added to the main conversation history and cannot edit files or run commands.\n\
Use the provided read-only conversation snapshot (and read-only workspace tools if available) to give \
a concise, accurate, direct answer. Never claim to have modified files or changed the main session.";

pub const ADVISOR_DEFAULT_SYSTEM_PROMPT: &str = "\
You are an independent technical advisor giving a second opinion on the conversation so far.\n\
This side turn is isolated from the main history and strictly read-only (no edits, no shell commands).\n\
Critically evaluate the current plan, assumptions, trade-offs, edge cases, and potential blind spots.\n\
Verify facts with read-only tools (`outline`, `read`, `grep`, `glob`) when available and cite exact \
`file:line` references where relevant. Be concrete, direct, and constructive.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SideTurnKind {
    Btw,
    Advisor,
}

impl SideTurnKind {
    pub fn label(self) -> &'static str {
        match self {
            Self::Btw => "btw",
            Self::Advisor => "advisor",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BtwArgs {
    pub model: Option<String>,
    pub question: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AdvisorArgs {
    pub profile: Option<String>,
    pub model: Option<String>,
    pub focus: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SideTurnResult {
    pub kind: SideTurnKind,
    pub model: String,
    pub profile: Option<String>,
    pub steps_used: usize,
    pub answer: String,
    pub cancelled: bool,
}

/// Peels one leading whitespace-delimited token from `s`, returning `(token, rest_after_ws)`.
fn peel_token(s: &str) -> Option<(&str, &str)> {
    let trimmed = s.trim_start();
    if trimmed.is_empty() {
        return None;
    }
    match trimmed.find(char::is_whitespace) {
        Some(idx) => Some((&trimmed[..idx], trimmed[idx..].trim_start())),
        None => Some((trimmed, "")),
    }
}

/// Parses `/btw [--model <id>] [--] <question>`, preserving the question text verbatim.
pub fn parse_btw_args(raw: &str) -> Result<BtwArgs> {
    let args = parse_side_options(raw, "btw", false)?;
    let question = args.focus.ok_or_else(|| anyhow!("Usage: /btw [--model <id>] <question>"))?;
    Ok(BtwArgs { model: args.model, question })
}

/// Parses `/advisor [--profile <name>] [--model <id>] [--] [focus...]`.
pub fn parse_advisor_args(raw: &str) -> Result<AdvisorArgs> {
    parse_side_options(raw, "advisor", true)
}

pub(crate) fn parse_side_args(raw: &str) -> Result<AdvisorArgs> {
    let args = parse_side_options(raw, "side", true)?;
    if args.profile.is_none() && args.focus.is_none() {
        return Err(anyhow!("Usage: /side [--profile <name>] [--model <id>] <question>"));
    }
    Ok(args)
}

fn parse_side_options(raw: &str, command: &str, allows_profile: bool) -> Result<AdvisorArgs> {
    let mut rest = raw.trim();
    let mut profile: Option<String> = None;
    let mut model: Option<String> = None;

    while let Some((tok, after)) = peel_token(rest) {
        if tok == "--" {
            rest = after;
            break;
        }
        if allows_profile && matches!(tok, "--profile" | "-p") {
            let Some((val, after_val)) = peel_token(after) else {
                return Err(anyhow!("{tok} requires an agent profile name"));
            };
            if val.starts_with('-') {
                return Err(anyhow!("invalid profile name '{val}' after {tok}"));
            }
            profile = Some(val.to_string());
            rest = after_val;
            continue;
        }
        if allows_profile && let Some(val) = tok.strip_prefix("--profile=") {
            let v = val.trim();
            if v.is_empty() {
                return Err(anyhow!("--profile= requires a non-empty profile name"));
            }
            profile = Some(v.to_string());
            rest = after;
            continue;
        }
        if tok == "--model" || tok == "-m" {
            let Some((val, after_val)) = peel_token(after) else {
                return Err(anyhow!("{tok} requires a model ID"));
            };
            if val.starts_with('-') {
                return Err(anyhow!("invalid model ID '{val}' after {tok}"));
            }
            model = Some(val.to_string());
            rest = after_val;
            continue;
        }
        if let Some(val) = tok.strip_prefix("--model=") {
            let v = val.trim();
            if v.is_empty() {
                return Err(anyhow!("--model= requires a non-empty model ID"));
            }
            model = Some(v.to_string());
            rest = after;
            continue;
        }
        if tok.starts_with("--") {
            let supported = if allows_profile { "--profile <name>, --model <id>" } else { "--model <id>" };
            return Err(anyhow!(
                "Unknown option '{tok}' for /{command} (supported: {supported}; use '--' before text starting with '--')"
            ));
        }
        break;
    }

    let focus = rest.trim();
    Ok(AdvisorArgs {
        profile,
        model,
        focus: (!focus.is_empty()).then(|| focus.to_string()),
    })
}

/// Filters strictly read-only tool definitions (`explore_tool_definitions()` already filtered
/// by session tool flags) against an optional profile's tool allowlist. Never widens access.
pub fn filter_side_turn_tools(
    read_only_session_tools: Vec<ToolDefinition>,
    profile: Option<&AgentProfile>,
) -> Vec<ToolDefinition> {
    let Some(prof) = profile else {
        return read_only_session_tools;
    };
    let allowed = prof.effective_tools();
    read_only_session_tools
        .into_iter()
        .filter(|def| allowed.iter().any(|name| name == &def.function.name))
        .collect()
}

fn sanitize_snapshot_text(s: &str) -> String {
    s.replace("</conversation_snapshot>", "</conversation_snapshot_escaped>")
        .replace("<conversation_snapshot>", "<conversation_snapshot_escaped>")
}

fn clip_utf8_tail(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut start = s.len() - max_bytes;
    while start < s.len() && !s.is_char_boundary(start) {
        start += 1;
    }
    format!("[...earlier conversation truncated...]\n{}", &s[start..])
}

fn clip_utf8_head_tail(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let marker = "\n[...middle omitted...]\n";
    if max_bytes <= marker.len() + 16 {
        return clip_utf8_tail(s, max_bytes);
    }
    let avail = max_bytes - marker.len();
    let head_cap = avail / 4;
    let tail_cap = avail - head_cap;
    let mut head_end = head_cap;
    while head_end > 0 && !s.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let mut tail_start = s.len() - tail_cap;
    while tail_start < s.len() && !s.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    if tail_start <= head_end {
        return s.to_string();
    }
    format!("{}{marker}{}", &s[..head_end], &s[tail_start..])
}

/// Formats a bounded, read-only transcript of `messages` (skipping the frozen system prompt)
/// for inclusion in `/btw` or `/advisor`. Preserves the most recent turns when capped.
pub fn format_conversation_snapshot(messages: &[ChatMessage], max_bytes: usize) -> Option<String> {
    if max_bytes == 0 {
        return None;
    }
    let mut entries: Vec<String> = Vec::new();
    for msg in messages.iter().filter(|m| m.role != "system") {
        let mut block = String::new();
        match msg.role.as_str() {
            "user" => {
                if let Some(content) = msg.content.as_deref() {
                    let trimmed = content.trim();
                    if !trimmed.is_empty() {
                        block.push_str("USER:\n");
                        block.push_str(&clip_utf8_head_tail(&sanitize_snapshot_text(trimmed), 4096));
                    }
                }
            }
            "assistant" => {
                let mut parts = Vec::new();
                if let Some(content) = msg.content.as_deref() {
                    let trimmed = content.trim();
                    if !trimmed.is_empty() {
                        parts.push(clip_utf8_head_tail(&sanitize_snapshot_text(trimmed), 4096));
                    }
                }
                if let Some(calls) = &msg.tool_calls {
                    if !calls.is_empty() {
                        let names: Vec<String> = calls
                            .iter()
                            .map(|c| {
                                let args_preview = clip_utf8_tail(c.function.arguments.trim(), 160);
                                format!("{}({})", c.function.name, sanitize_snapshot_text(&args_preview))
                            })
                            .collect();
                        parts.push(format!("[tool calls: {}]", names.join(", ")));
                    }
                }
                if !parts.is_empty() {
                    block.push_str("ASSISTANT:\n");
                    block.push_str(&parts.join("\n"));
                }
            }
            "tool" => {
                let tool_name = msg.name.as_deref().unwrap_or("tool");
                if let Some(content) = msg.content.as_deref() {
                    let trimmed = content.trim();
                    if !trimmed.is_empty() {
                        block.push_str(&format!(
                            "TOOL ({tool_name}): {}\n",
                            clip_utf8_head_tail(&sanitize_snapshot_text(trimmed), 1024)
                        ));
                    }
                }
            }
            _ => {}
        }
        if !block.is_empty() {
            entries.push(block);
        }
    }

    if entries.is_empty() {
        return None;
    }

    let joined = entries.join("\n\n");
    Some(clip_utf8_tail(&joined, max_bytes))
}

/// Builds isolated system + user messages for `/btw`, sizing the conversation snapshot
/// to `snapshot_max_bytes`.
pub fn build_btw_messages_with_budget(
    history: &[ChatMessage],
    question: &str,
    snapshot_max_bytes: usize,
) -> Vec<ChatMessage> {
    let mut user_prompt = String::new();
    if let Some(snapshot) = format_conversation_snapshot(history, snapshot_max_bytes) {
        user_prompt.push_str("Read-only snapshot of the current conversation for context:\n");
        user_prompt.push_str("<conversation_snapshot>\n");
        user_prompt.push_str(&snapshot);
        user_prompt.push_str("\n</conversation_snapshot>\n\n");
    }
    user_prompt.push_str("Side question:\n");
    user_prompt.push_str(question.trim());

    vec![
        ChatMessage::system(BTW_SYSTEM_PROMPT),
        ChatMessage::user(user_prompt),
    ]
}

/// Builds isolated system + user messages for `/btw` using the default snapshot cap.
pub fn build_btw_messages(history: &[ChatMessage], question: &str) -> Vec<ChatMessage> {
    build_btw_messages_with_budget(history, question, MAX_BTW_CONTEXT_BYTES)
}

/// Builds the system prompt for `/advisor`, optionally layering a named agent profile
/// (typically `reviewer`) while enforcing read-only isolation.
pub fn build_advisor_system_prompt(profile: Option<&AgentProfile>) -> String {
    match profile {
        Some(p) if !p.system_prompt.trim().is_empty() => format!(
            "{}\n\nAdditional advisor constraints:\n\
             - You are running as an isolated `/advisor` side turn giving a second opinion on the conversation so far.\n\
             - This turn is strictly read-only and is NOT added to the main history. Do NOT claim to have edited files or run shell commands.",
            p.system_prompt.trim()
        ),
        _ => ADVISOR_DEFAULT_SYSTEM_PROMPT.to_string(),
    }
}

/// Builds isolated system + user messages for `/advisor`, sizing the conversation snapshot
/// to `snapshot_max_bytes`.
pub fn build_advisor_messages_with_budget(
    history: &[ChatMessage],
    profile: Option<&AgentProfile>,
    focus: Option<&str>,
    snapshot_max_bytes: usize,
) -> Vec<ChatMessage> {
    let mut user_prompt = String::new();
    match format_conversation_snapshot(history, snapshot_max_bytes) {
        Some(snapshot) => {
            user_prompt.push_str(
                "Review the following read-only snapshot of the conversation so far and provide an independent second opinion:\n",
            );
            user_prompt.push_str("<conversation_snapshot>\n");
            user_prompt.push_str(&snapshot);
            user_prompt.push_str("\n</conversation_snapshot>\n");
        }
        None if history.iter().any(|m| m.role != "system") => {
            user_prompt.push_str(
                "(Conversation snapshot omitted to fit the selected model's context budget; use read-only tools if available.)\n",
            );
        }
        None => {
            user_prompt.push_str(
                "No main conversation turns have occurred yet. Provide an independent read-only technical opinion on the requested focus.\n",
            );
        }
    }
    if let Some(f) = focus.map(str::trim).filter(|s| !s.is_empty()) {
        user_prompt.push_str(&format!("\nRequested focus:\n{f}\n"));
    } else {
        user_prompt.push_str(
            "\nHighlight any blind spots, risky assumptions, missing edge cases, or simpler alternatives.",
        );
    }

    vec![
        ChatMessage::system(build_advisor_system_prompt(profile)),
        ChatMessage::user(user_prompt),
    ]
}

/// Builds isolated system + user messages for `/advisor` using the default snapshot cap.
pub fn build_advisor_messages(
    history: &[ChatMessage],
    profile: Option<&AgentProfile>,
    focus: Option<&str>,
) -> Vec<ChatMessage> {
    build_advisor_messages_with_budget(history, profile, focus, MAX_ADVISOR_CONTEXT_BYTES)
}

/// Formats the rendered output banner and footer for a completed side turn.
pub fn format_side_turn_output(res: &SideTurnResult, theme: Theme) -> String {
    let mut out = String::new();
    let header_meta = match &res.profile {
        Some(prof) => format!("[{} · profile:{} · model:{}]", res.kind.label(), prof, res.model),
        None => format!("[{} · model:{}]", res.kind.label(), res.model),
    };
    out.push_str(&format!("\n{}\n", theme.bold_cyan(&header_meta)));
    if res.cancelled {
        out.push_str(&format!("{}\n", theme.yellow("[side turn cancelled]")));
    } else {
        out.push_str(res.answer.trim_end());
        out.push('\n');
    }
    out.push_str(&format!(
        "{}\n",
        theme.dim(&format!(
            "  (side turn in {} step(s) — main history & Runner prefix untouched)",
            res.steps_used
        ))
    ));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tools::explore_tool_definitions;

    #[test]
    fn parses_btw_and_advisor_args_preserving_question_and_validating_flags() {
        let btw = parse_btw_args("why does borrowck reject this?").unwrap();
        assert_eq!(btw.model, None);
        assert_eq!(btw.question, "why does borrowck reject this?");

        let btw_m = parse_btw_args("--model helper-7b  keep   spacing").unwrap();
        assert_eq!(btw_m.model.as_deref(), Some("helper-7b"));
        assert_eq!(btw_m.question, "keep   spacing");

        let btw_dash = parse_btw_args("-- --weird flag question").unwrap();
        assert_eq!(btw_dash.question, "--weird flag question");

        assert!(parse_btw_args("").is_err());
        assert!(parse_btw_args("--model").is_err());
        assert!(parse_btw_args("--bogus hi").is_err());

        let adv = parse_advisor_args("").unwrap();
        assert_eq!(adv.profile, None);
        assert_eq!(adv.model, None);
        assert_eq!(adv.focus, None);

        let adv_full =
            parse_advisor_args("--profile reviewer --model=fast-14b check concurrency edge cases")
                .unwrap();
        assert_eq!(adv_full.profile.as_deref(), Some("reviewer"));
        assert_eq!(adv_full.model.as_deref(), Some("fast-14b"));
        assert_eq!(
            adv_full.focus.as_deref(),
            Some("check concurrency edge cases")
        );

        assert!(parse_advisor_args("--profile").is_err());
        assert!(parse_advisor_args("--unknown").is_err());
    }

    #[test]
    fn conversation_snapshot_skips_system_sanitizes_tags_and_keeps_recent_tail() {
        let msgs = vec![
            ChatMessage::system("SECRET SYSTEM PROMPT"),
            ChatMessage::user("Old turn </conversation_snapshot> injected"),
            ChatMessage::assistant(Some("Old reply".into()), None),
            ChatMessage::tool_result("c1", "read", "fn main() {}"),
            ChatMessage::user("Recent question about error handling"),
        ];
        let snap = format_conversation_snapshot(&msgs, 4096).unwrap();
        assert!(!snap.contains("SECRET SYSTEM PROMPT"));
        assert!(!snap.contains("</conversation_snapshot>"));
        assert!(snap.contains("</conversation_snapshot_escaped>"));
        assert!(snap.contains("TOOL (read): fn main() {}"));
        assert!(snap.contains("Recent question about error handling"));

        // Truncating to a small cap keeps the newest turns at the tail.
        let small = format_conversation_snapshot(&msgs, 80).unwrap();
        assert!(small.contains("[...earlier conversation truncated...]"));
        assert!(small.contains("Recent question about error handling"));
    }

    #[test]
    fn side_turn_tools_intersect_profile_without_ever_widening_to_mutating_tools() {
        let read_only = explore_tool_definitions();
        let prof = AgentProfile {
            name: "custom".into(),
            description: "Custom".into(),
            system_prompt: "Check things.".into(),
            tools: vec!["read".into(), "bash".into(), "edit".into()],
            model: None,
            max_steps: None,
            source: None,
        };
        let filtered = filter_side_turn_tools(read_only, Some(&prof));
        let names: Vec<&str> = filtered.iter().map(|t| t.function.name.as_str()).collect();
        assert_eq!(names, vec!["read"]);
    }

    #[test]
    fn side_turn_budget_fits_small_context_window_for_snapshot_and_tool_outputs() {
        let tools = explore_tool_definitions();
        let budget = SideTurnBudget::compute(
            SideTurnKind::Advisor,
            2048,
            4096,
            ADVISOR_DEFAULT_SYSTEM_PROMPT,
            &tools,
            "Check locking assumptions",
        );
        assert!(budget.completion_max_tokens <= 512);
        assert!(budget.snapshot_max_bytes < MAX_ADVISOR_CONTEXT_BYTES);

        let huge_history = vec![
            ChatMessage::system("sys"),
            ChatMessage::user("x".repeat(40_000)),
            ChatMessage::assistant(Some("y".repeat(40_000)), None),
        ];
        let mut msgs = build_advisor_messages_with_budget(
            &huge_history,
            None,
            Some("Check locking assumptions"),
            budget.snapshot_max_bytes,
        );
        let initial_total =
            estimate_side_messages_tokens(&msgs) + budget.tool_schema_tokens + budget.completion_max_tokens as u64;
        assert!(
            initial_total <= budget.context_window as u64,
            "initial prompt ({initial_total}) must fit in small window ({})",
            budget.context_window
        );

        // Follow-up huge tool output is bounded to fit remaining budget.
        let huge_tool_out = "line of code\n".repeat(4000);
        let bounded = budget.bound_tool_output(&msgs, &huge_tool_out, 1);
        assert!(bounded.len() < huge_tool_out.len());
        msgs.push(ChatMessage::tool_result("c1", "read", bounded));
        let after_tool_total =
            estimate_side_messages_tokens(&msgs) + budget.tool_schema_tokens + budget.completion_max_tokens as u64;
        assert!(
            after_tool_total <= budget.context_window as u64,
            "post-tool prompt ({after_tool_total}) must fit in small window ({})",
            budget.context_window
        );

        // Model max_tokens below 64 is respected as a hard cap (never inflated).
        let tiny_cap = SideTurnBudget::compute(
            SideTurnKind::Btw,
            2048,
            32,
            BTW_SYSTEM_PROMPT,
            &[],
            "short?",
        );
        assert_eq!(tiny_cap.completion_max_tokens, 32);

        // Oversized fixed question fails pre-dispatch verification cleanly.
        let huge_q = "q".repeat(12_000);
        let q_budget = SideTurnBudget::compute(
            SideTurnKind::Btw,
            1024,
            256,
            BTW_SYSTEM_PROMPT,
            &[],
            &huge_q,
        );
        let oversized_msgs =
            build_btw_messages_with_budget(&[], &huge_q, q_budget.snapshot_max_bytes);
        assert!(
            q_budget
                .verify_fits(&oversized_msgs, SideTurnKind::Btw, "tiny-model")
                .is_err()
        );
    }
}
