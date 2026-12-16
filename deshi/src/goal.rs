//! Persistent verified goals (`/goal`).
//!
//! Runs multi-turn work toward an objective until an explicit verifier accepts
//! (a shell command such as the test suite, or a read-only reviewer profile) or
//! until a turn or token budget runs out. Progress is surfaced in the pane status
//! line, in Dojo (`TaskProgress`), on the session's Bocka claim, and persisted in
//! `SessionStore` for `/goal pause`, `/goal resume`, and `/goal clear`.

use crate::jobs::{ShellProcessGroup, shell_command};
use crate::profiles::AgentProfile;
use crate::runner::ChatMessage;
use crate::spill::OutputCapture;
use crate::tasks::{TaskItem, TaskStatus};
use crate::ui::{Theme, format_token_count};
use anyhow::{Result, anyhow};
use serde::{Deserialize, Serialize};
use std::future::Future;
use std::path::Path;
use std::time::Duration;
use tokio::io::AsyncReadExt;

pub const DEFAULT_GOAL_MAX_TURNS: usize = 8;
pub const MAX_GOAL_TURNS_CAP: usize = 50;
pub const DEFAULT_GOAL_VERIFY_TIMEOUT_SECS: u64 = 120;
pub const MAX_GOAL_VERIFY_TIMEOUT_SECS: u64 = 600;
const MAX_VERIFIER_HEAD_BYTES: usize = 4 * 1024;
const MAX_VERIFIER_TAIL_BYTES: usize = 8 * 1024;
const MAX_VERIFIER_DETAILS_CHARS: usize = 4000;

/// How a goal checks whether the objective has been achieved.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum GoalVerifier {
    /// Run a shell command in the workspace; exit 0 accepts, non-zero feeds output back.
    Command {
        command: String,
        #[serde(default = "default_verify_timeout_secs")]
        timeout_secs: u64,
    },
    /// Run an isolated read-only reviewer profile turn requiring an explicit `VERDICT: PASS`.
    Reviewer { profile: String },
}

fn default_verify_timeout_secs() -> u64 {
    DEFAULT_GOAL_VERIFY_TIMEOUT_SECS
}

impl GoalVerifier {
    pub fn short_label(&self) -> String {
        match self {
            Self::Command { command, .. } => {
                let first = command.lines().next().unwrap_or(command).trim();
                clip_chars(first, 48)
            }
            Self::Reviewer { profile } => format!("reviewer:{profile}"),
        }
    }

    pub fn describe(&self) -> String {
        match self {
            Self::Command {
                command,
                timeout_secs,
            } => format!("command `{command}` (timeout {timeout_secs}s)"),
            Self::Reviewer { profile } => format!("reviewer profile `{profile}`"),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum GoalStatus {
    Running,
    Paused,
    Passed,
    BudgetExhausted,
    Cancelled,
    Failed,
}

impl GoalStatus {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Running => "running",
            Self::Paused => "paused",
            Self::Passed => "passed",
            Self::BudgetExhausted => "budget-exhausted",
            Self::Cancelled => "cancelled",
            Self::Failed => "failed",
        }
    }

    pub fn is_terminal(self) -> bool {
        matches!(
            self,
            Self::Passed | Self::BudgetExhausted | Self::Cancelled | Self::Failed
        )
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalVerificationRecord {
    pub attempt: usize,
    pub passed: bool,
    pub summary: String,
    pub details: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct GoalState {
    pub objective: String,
    pub verifier: GoalVerifier,
    pub status: GoalStatus,
    pub turns_used: usize,
    pub max_turns: usize,
    pub tokens_used: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_tokens: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_verification: Option<GoalVerificationRecord>,
    /// Set to `true` when loaded from a session JSONL file with a command verifier so
    /// resuming an imported or previously persisted session never runs an unconfirmed
    /// shell command silently.
    #[serde(skip)]
    pub needs_confirm_on_resume: bool,
}

impl GoalState {
    pub fn new(
        objective: String,
        verifier: GoalVerifier,
        max_turns: usize,
        max_tokens: Option<u64>,
    ) -> Self {
        Self {
            objective,
            verifier,
            status: GoalStatus::Running,
            turns_used: 0,
            max_turns: max_turns.clamp(1, MAX_GOAL_TURNS_CAP),
            tokens_used: 0,
            max_tokens,
            last_verification: None,
            needs_confirm_on_resume: false,
        }
    }

    pub fn budget_exhausted(&self) -> bool {
        self.turns_used >= self.max_turns
            || self
                .max_tokens
                .is_some_and(|cap| self.tokens_used >= cap)
    }

    pub fn budget_reason(&self) -> Option<String> {
        if let Some(cap) = self.max_tokens {
            if self.tokens_used >= cap {
                return Some(format!(
                    "token budget reached ({} / {} tok)",
                    format_token_count(self.tokens_used),
                    format_token_count(cap)
                ));
            }
        }
        if self.turns_used >= self.max_turns {
            return Some(format!(
                "turn budget reached ({}/{})",
                self.turns_used, self.max_turns
            ));
        }
        None
    }

    /// Compact fragment rendered in the pane status line.
    pub fn format_status_summary(&self) -> String {
        let mut s = format!(
            "goal:{} {}/{}",
            self.status.as_str(),
            self.turns_used,
            self.max_turns
        );
        if let Some(cap) = self.max_tokens {
            s.push_str(&format!(
                " ({}/{})",
                format_token_count(self.tokens_used),
                format_token_count(cap)
            ));
        }
        s
    }

    /// Builds the prompt sent to the main agent for the next iteration.
    pub fn build_iteration_prompt(&self) -> String {
        let ver_label = self.verifier.describe();
        if let Some(prev) = &self.last_verification {
            if !prev.passed {
                return format!(
                    "Goal iteration {}/{} — verifier ({ver_label}) did NOT pass on attempt {} ({}).\n\
                     Verifier feedback:\n{}\n\n\
                     Continue working to satisfy the goal objective:\n{}",
                    self.turns_used,
                    self.max_turns,
                    prev.attempt,
                    prev.summary,
                    clip_chars(&prev.details, MAX_VERIFIER_DETAILS_CHARS),
                    self.objective
                );
            }
        }
        format!(
            "Goal iteration {}/{}:\n{}\n\n\
             Work toward this objective directly. After your turn completes, the verifier ({ver_label}) will evaluate the workspace.",
            self.turns_used, self.max_turns, self.objective
        )
    }

    /// Builds structured `(done, total, active, items)` progress for Dojo `TaskProgress`
    /// (and downstream Bocka claims), preserving any existing user `todo` items.
    pub fn to_dojo_progress(
        &self,
        existing_tasks: &[TaskItem],
        verifying_now: bool,
    ) -> (usize, usize, Option<String>, Vec<TaskItem>) {
        let mut items: Vec<TaskItem> = existing_tasks.to_vec();
        let obj_preview = clip_chars(&self.objective, 64);
        let ver_preview = self.verifier.short_label();

        let work_status = match self.status {
            GoalStatus::Passed => TaskStatus::Done,
            GoalStatus::Running if !verifying_now => TaskStatus::InProgress,
            GoalStatus::Running => TaskStatus::Done,
            _ => TaskStatus::Pending,
        };
        let verify_status = match self.status {
            GoalStatus::Passed => TaskStatus::Done,
            GoalStatus::Running if verifying_now => TaskStatus::InProgress,
            _ => TaskStatus::Pending,
        };

        items.push(TaskItem {
            id: "goal-work".into(),
            content: format!(
                "Goal ({}/{}): {obj_preview}",
                self.turns_used, self.max_turns
            ),
            status: work_status,
        });
        items.push(TaskItem {
            id: "goal-verify".into(),
            content: format!("Verify: {ver_preview}"),
            status: verify_status,
        });

        let done = items.iter().filter(|t| t.status == TaskStatus::Done).count();
        let total = items.len();
        let active = match self.status {
            GoalStatus::Running if verifying_now => Some(format!(
                "goal [{}/{}] verifying {}",
                self.turns_used, self.max_turns, ver_preview
            )),
            GoalStatus::Running => Some(format!(
                "goal [{}/{}] {}",
                self.turns_used, self.max_turns, obj_preview
            )),
            GoalStatus::Paused => Some(format!(
                "goal paused [{}/{}] {}",
                self.turns_used, self.max_turns, obj_preview
            )),
            _ => None,
        };
        (done, total, active, items)
    }
}

/// Parsed `/goal` command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GoalCommand {
    Status,
    Pause,
    Resume { allow_command: bool },
    Clear,
    Start {
        objective: String,
        verifier: GoalVerifier,
        max_turns: usize,
        max_tokens: Option<u64>,
    },
}

/// Peels one leading shell-style token (supporting single/double quotes and backslash escapes),
/// returning `(unquoted_token, remaining_slice)`.
fn peel_quoted_token(input: &str) -> Result<Option<(String, &str)>> {
    let s = input.trim_start();
    if s.is_empty() {
        return Ok(None);
    }
    let mut out = String::new();
    let mut chars = s.char_indices().peekable();
    let mut in_single = false;
    let mut in_double = false;
    let mut end_idx = s.len();

    while let Some((idx, ch)) = chars.next() {
        if in_single {
            if ch == '\'' {
                in_single = false;
            } else {
                out.push(ch);
            }
            continue;
        }
        if in_double {
            match ch {
                '"' => in_double = false,
                '\\' => {
                    if let Some((_, next)) = chars.next() {
                        out.push(next);
                    } else {
                        return Err(anyhow!("unterminated escape inside double quotes"));
                    }
                }
                _ => out.push(ch),
            }
            continue;
        }
        match ch {
            '\'' => in_single = true,
            '"' => in_double = true,
            '\\' => {
                if let Some((_, next)) = chars.next() {
                    out.push(next);
                } else {
                    out.push('\\');
                }
            }
            c if c.is_whitespace() => {
                end_idx = idx;
                break;
            }
            _ => out.push(ch),
        }
    }

    if in_single || in_double {
        return Err(anyhow!("unterminated quote in /goal arguments"));
    }
    Ok(Some((out, s[end_idx..].trim_start())))
}

/// Parses `/goal [status|pause|resume|clear | [--verify <cmd>|--reviewer [profile]] [--max-turns N] [--max-tokens N] [--timeout S] <objective>]`.
pub fn parse_goal_command(raw: &str) -> Result<GoalCommand> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Ok(GoalCommand::Status);
    }
    match trimmed.to_ascii_lowercase().as_str() {
        "status" | "show" => return Ok(GoalCommand::Status),
        "pause" => return Ok(GoalCommand::Pause),
        "resume" | "continue" => {
            return Ok(GoalCommand::Resume {
                allow_command: false,
            });
        }
        "resume --allow-command" | "continue --allow-command" => {
            return Ok(GoalCommand::Resume {
                allow_command: true,
            });
        }
        "clear" | "stop" | "cancel" => return Ok(GoalCommand::Clear),
        _ => {}
    }

    parse_goal_start(trimmed, None)
}

pub(crate) fn parse_plan_goal(raw: &str, plan: &str) -> Result<GoalCommand> {
    parse_goal_start(raw.trim(), Some(plan))
}

fn parse_goal_start(raw: &str, fixed_objective: Option<&str>) -> Result<GoalCommand> {
    let mut rest = raw;
    let mut verify_cmd: Option<String> = None;
    let mut reviewer_profile: Option<String> = None;
    let mut max_turns = DEFAULT_GOAL_MAX_TURNS;
    let mut max_tokens: Option<u64> = None;
    let mut timeout_secs = DEFAULT_GOAL_VERIFY_TIMEOUT_SECS;

    while let Some((tok, after)) = peel_quoted_token(rest)? {
        if tok == "--" {
            rest = after;
            break;
        }
        if matches!(tok.as_str(), "--verify" | "--cmd" | "-v") {
            let Some((cmd, after_cmd)) = peel_quoted_token(after)? else {
                return Err(anyhow!("{tok} requires a shell command string"));
            };
            if cmd.trim().is_empty() {
                return Err(anyhow!("{tok} command cannot be empty"));
            }
            verify_cmd = Some(cmd);
            rest = after_cmd;
            continue;
        }
        if let Some(cmd) = tok
            .strip_prefix("--verify=")
            .or_else(|| tok.strip_prefix("--cmd="))
        {
            let c = cmd.trim();
            if c.is_empty() {
                return Err(anyhow!("--verify= command cannot be empty"));
            }
            verify_cmd = Some(c.to_string());
            rest = after;
            continue;
        }
        if matches!(tok.as_str(), "--reviewer" | "--profile" | "-r") {
            // `--profile <name>` always expects a name; `--reviewer` accepts an optional profile
            // if the next token does not start with `-` and there is still objective text after it.
            if tok == "--profile" {
                let Some((prof, after_p)) = peel_quoted_token(after)? else {
                    return Err(anyhow!("--profile requires an agent profile name"));
                };
                if prof.trim().is_empty() || prof.starts_with('-') {
                    return Err(anyhow!("invalid profile name '{prof}'"));
                }
                reviewer_profile = Some(prof);
                rest = after_p;
            } else {
                reviewer_profile = Some("reviewer".to_string());
                rest = after;
            }
            continue;
        }
        if let Some(prof) = tok
            .strip_prefix("--reviewer=")
            .or_else(|| tok.strip_prefix("--profile="))
        {
            let p = prof.trim();
            if p.is_empty() {
                return Err(anyhow!("--reviewer= requires a non-empty profile name"));
            }
            reviewer_profile = Some(p.to_string());
            rest = after;
            continue;
        }
        if matches!(tok.as_str(), "--max-turns" | "--turns") {
            let Some((val, after_v)) = peel_quoted_token(after)? else {
                return Err(anyhow!("{tok} requires a positive integer"));
            };
            let n: usize = val
                .parse()
                .map_err(|_| anyhow!("invalid {tok} value '{val}' (expected 1..={MAX_GOAL_TURNS_CAP})"))?;
            if n == 0 || n > MAX_GOAL_TURNS_CAP {
                return Err(anyhow!("{tok} must be between 1 and {MAX_GOAL_TURNS_CAP}"));
            }
            max_turns = n;
            rest = after_v;
            continue;
        }
        if let Some(val) = tok
            .strip_prefix("--max-turns=")
            .or_else(|| tok.strip_prefix("--turns="))
        {
            let n: usize = val
                .parse()
                .map_err(|_| anyhow!("invalid --max-turns value '{val}' (expected 1..={MAX_GOAL_TURNS_CAP})"))?;
            if n == 0 || n > MAX_GOAL_TURNS_CAP {
                return Err(anyhow!("--max-turns must be between 1 and {MAX_GOAL_TURNS_CAP}"));
            }
            max_turns = n;
            rest = after;
            continue;
        }
        if matches!(tok.as_str(), "--max-tokens" | "--tokens") {
            let Some((val, after_v)) = peel_quoted_token(after)? else {
                return Err(anyhow!("{tok} requires a positive integer token budget"));
            };
            let n = parse_token_budget(&val)?;
            max_tokens = Some(n);
            rest = after_v;
            continue;
        }
        if let Some(val) = tok
            .strip_prefix("--max-tokens=")
            .or_else(|| tok.strip_prefix("--tokens="))
        {
            max_tokens = Some(parse_token_budget(val)?);
            rest = after;
            continue;
        }
        if tok == "--timeout" {
            let Some((val, after_v)) = peel_quoted_token(after)? else {
                return Err(anyhow!("--timeout requires seconds (1..={MAX_GOAL_VERIFY_TIMEOUT_SECS})"));
            };
            let s: u64 = val
                .parse()
                .map_err(|_| anyhow!("invalid --timeout value '{val}'"))?;
            if s == 0 || s > MAX_GOAL_VERIFY_TIMEOUT_SECS {
                return Err(anyhow!(
                    "--timeout must be between 1 and {MAX_GOAL_VERIFY_TIMEOUT_SECS} seconds"
                ));
            }
            timeout_secs = s;
            rest = after_v;
            continue;
        }
        if let Some(val) = tok.strip_prefix("--timeout=") {
            let s: u64 = val
                .parse()
                .map_err(|_| anyhow!("invalid --timeout value '{val}'"))?;
            if s == 0 || s > MAX_GOAL_VERIFY_TIMEOUT_SECS {
                return Err(anyhow!(
                    "--timeout must be between 1 and {MAX_GOAL_VERIFY_TIMEOUT_SECS} seconds"
                ));
            }
            timeout_secs = s;
            rest = after;
            continue;
        }
        if tok.starts_with("--") {
            return Err(anyhow!(
                "Unknown option '{tok}' for /goal (supported: --verify <cmd>, --reviewer[=<profile>], --profile <name>, --max-turns <N>, --max-tokens <N>, --timeout <S>; use '--' before objective starting with '--')"
            ));
        }
        break;
    }

    if verify_cmd.is_some() && reviewer_profile.is_some() {
        return Err(anyhow!(
            "Specify either --verify <cmd> or --reviewer/--profile, not both"
        ));
    }

    let objective = if let Some(plan) = fixed_objective {
        if !rest.trim().is_empty() {
            return Err(anyhow!("Use verifier and budget options only. The approved plan supplies the objective."));
        }
        plan.trim()
    } else {
        rest.trim()
    };
    if objective.is_empty() {
        return Err(anyhow!(
            "Usage: /goal [--verify \"<cmd>\" | --reviewer[=<profile>]] [--max-turns N] [--max-tokens N] <objective>"
        ));
    }

    let verifier = match (verify_cmd, reviewer_profile) {
        (Some(command), None) => GoalVerifier::Command {
            command,
            timeout_secs,
        },
        (None, Some(profile)) => GoalVerifier::Reviewer { profile },
        (None, None) => GoalVerifier::Reviewer {
            profile: "reviewer".to_string(),
        },
        (Some(_), Some(_)) => unreachable!(),
    };

    Ok(GoalCommand::Start {
        objective: objective.to_string(),
        verifier,
        max_turns,
        max_tokens,
    })
}

fn parse_token_budget(raw: &str) -> Result<u64> {
    let s = raw.trim().to_ascii_lowercase();
    let val = if let Some(k) = s.strip_suffix('k') {
        let base: f64 = k
            .parse()
            .map_err(|_| anyhow!("invalid token budget '{raw}'"))?;
        if !base.is_finite() || base <= 0.0 {
            return Err(anyhow!("token budget must be positive"));
        }
        (base * 1000.0).round() as u64
    } else if let Some(m) = s.strip_suffix('m') {
        let base: f64 = m
            .parse()
            .map_err(|_| anyhow!("invalid token budget '{raw}'"))?;
        if !base.is_finite() || base <= 0.0 {
            return Err(anyhow!("token budget must be positive"));
        }
        (base * 1_000_000.0).round() as u64
    } else {
        s.parse::<u64>()
            .map_err(|_| anyhow!("invalid token budget '{raw}'"))?
    };
    if val == 0 {
        return Err(anyhow!("token budget must be greater than zero"));
    }
    Ok(val)
}

/// Builds the read-only system + user messages for a reviewer-profile goal verifier.
pub fn build_reviewer_verifier_messages(
    objective: &str,
    profile: Option<&AgentProfile>,
    attempt: usize,
    recent_summary: Option<&str>,
) -> Vec<ChatMessage> {
    let base_prompt = profile
        .map(|p| p.system_prompt.trim())
        .filter(|s| !s.is_empty())
        .unwrap_or(
            "You are a strict, read-only goal verifier. Inspect the workspace with read-only tools.",
        );
    let system_prompt = format!(
        "{base_prompt}\n\n\
         Goal verification protocol:\n\
         - You are verifying whether the workspace satisfies the user's goal objective.\n\
         - You ONLY have read-only tools (if enabled). Do NOT edit files or run commands.\n\
         - Inspect the actual files/changes carefully before deciding.\n\
         - End your response with a final standalone line containing EXACTLY one of:\n\
           VERDICT: PASS\n\
           VERDICT: FAIL\n\
         - If FAIL, list the concrete remaining gaps or bugs with exact `file:line` references above the verdict line."
    );

    let mut user = format!(
        "Verification attempt #{attempt}.\n\nGoal objective:\n{objective}\n"
    );
    if let Some(summary) = recent_summary.map(str::trim).filter(|s| !s.is_empty()) {
        user.push_str(&format!(
            "\nLatest agent report:\n{}\n",
            clip_chars(summary, 2000)
        ));
    }
    user.push_str("\nVerify whether the goal is fully satisfied and finish with `VERDICT: PASS` or `VERDICT: FAIL`.");

    vec![ChatMessage::system(system_prompt), ChatMessage::user(user)]
}

/// Strictly parses a reviewer verifier response. Fail-closed: ONLY an explicit
/// `VERDICT: PASS` line passes; missing verdict, ambiguous text, or `VERDICT: FAIL` fails.
pub fn parse_reviewer_verdict(raw: &str) -> (bool, String) {
    let mut last_verdict: Option<bool> = None;
    for line in raw.lines() {
        let cleaned = line
            .trim()
            .trim_matches(|c| matches!(c, '*' | '`' | '_' | ' ' | '\t'));
        let upper = cleaned.to_ascii_uppercase();
        if let Some(rest) = upper.strip_prefix("VERDICT:") {
            let token = rest
                .trim()
                .trim_matches(|c| matches!(c, '*' | '`' | '_' | '.' | '!' | ' '));
            if token == "PASS" {
                last_verdict = Some(true);
            } else if token == "FAIL" {
                last_verdict = Some(false);
            }
        }
    }
    match last_verdict {
        Some(true) => (true, "reviewer verdict: PASS".to_string()),
        Some(false) => (false, "reviewer verdict: FAIL".to_string()),
        None => (
            false,
            "reviewer verdict missing (fail-closed: expected `VERDICT: PASS` or `VERDICT: FAIL`)"
                .to_string(),
        ),
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CommandVerifyOutcome {
    Passed { summary: String, output: String },
    Failed { summary: String, output: String },
    Cancelled,
}

/// Runs a shell command verifier in its own process group with bounded output capture,
/// timeout, and cancellation support (killing the entire process group on timeout or cancel).
pub async fn run_command_verifier<F>(
    cwd: &Path,
    command: &str,
    timeout_secs: u64,
    cancel: F,
) -> Result<CommandVerifyOutcome>
where
    F: Future<Output = ()>,
{
    let mut child = shell_command(cwd, command).spawn()?;
    let mut group = ShellProcessGroup::new(&child);
    let mut stdout = child.stdout.take().expect("piped stdout");
    let mut stderr = child.stderr.take().expect("piped stderr");

    let mut capture = OutputCapture::new(None, MAX_VERIFIER_HEAD_BYTES, MAX_VERIFIER_TAIL_BYTES);
    let mut out_buf = [0u8; 4096];
    let mut err_buf = [0u8; 4096];
    let mut out_open = true;
    let mut err_open = true;

    let run_fut = async {
        loop {
            tokio::select! {
                status = child.wait(), if !out_open && !err_open => {
                    return status.map_err(anyhow::Error::from);
                }
                res = stdout.read(&mut out_buf), if out_open => {
                    match res {
                        Ok(0) => out_open = false,
                        Ok(n) => capture.append(&String::from_utf8_lossy(&out_buf[..n])),
                        Err(_) => out_open = false,
                    }
                }
                res = stderr.read(&mut err_buf), if err_open => {
                    match res {
                        Ok(0) => err_open = false,
                        Ok(n) => capture.append(&String::from_utf8_lossy(&err_buf[..n])),
                        Err(_) => err_open = false,
                    }
                }
            }
        }
    };

    tokio::pin!(cancel);
    let timed = tokio::select! {
        res = tokio::time::timeout(Duration::from_secs(timeout_secs), run_fut) => {
            match res {
                Ok(status_res) => Some(Ok(status_res)),
                Err(_) => Some(Err(format!("command verifier timed out after {timeout_secs}s"))),
            }
        }
        _ = &mut cancel => None,
    };

    match timed {
        None => {
            drop(group);
            let _ = child.start_kill();
            let _ = child.wait().await;
            Ok(CommandVerifyOutcome::Cancelled)
        }
        Some(Err(timeout_msg)) => {
            drop(group);
            let _ = child.start_kill();
            let _ = child.wait().await;
            let output = capture.finish();
            Ok(CommandVerifyOutcome::Failed {
                summary: timeout_msg,
                output,
            })
        }
        Some(Ok(status_res)) => {
            group.disarm();
            let status = status_res?;
            let output = capture.finish();
            if status.success() {
                Ok(CommandVerifyOutcome::Passed {
                    summary: "exit 0".to_string(),
                    output,
                })
            } else {
                let code = status
                    .code()
                    .map(|c| format!("exit {c}"))
                    .unwrap_or_else(|| "terminated by signal".to_string());
                Ok(CommandVerifyOutcome::Failed {
                    summary: code,
                    output,
                })
            }
        }
    }
}

pub fn format_goal_status(goal: Option<&GoalState>, theme: Theme) -> String {
    let Some(g) = goal else {
        return format!(
            "{}\n{}\n",
            theme.dim("No active goal."),
            theme.dim("Usage: /goal [--verify \"<cmd>\" | --reviewer[=<profile>]] [--max-turns N] [--max-tokens N] <objective>")
        );
    };
    let mut out = String::new();
    let status_colored = match g.status {
        GoalStatus::Passed => theme.green(g.status.as_str()),
        GoalStatus::Running => theme.cyan(g.status.as_str()),
        GoalStatus::Paused => theme.yellow(g.status.as_str()),
        GoalStatus::BudgetExhausted | GoalStatus::Cancelled | GoalStatus::Failed => {
            theme.red(g.status.as_str())
        }
    };
    out.push_str(&format!(
        "{} [{}]\n",
        theme.bold("Goal"),
        status_colored
    ));
    out.push_str(&format!("  objective: {}\n", g.objective));
    out.push_str(&format!("  verifier:  {}\n", g.verifier.describe()));
    let tok_str = match g.max_tokens {
        Some(cap) => format!(
            "{} / {} tok",
            format_token_count(g.tokens_used),
            format_token_count(cap)
        ),
        None => format!("{} tok (no cap)", format_token_count(g.tokens_used)),
    };
    out.push_str(&format!(
        "  budget:    turns {}/{}, {tok_str}\n",
        g.turns_used, g.max_turns
    ));
    if let Some(last) = &g.last_verification {
        let tag = if last.passed {
            theme.green("PASS")
        } else {
            theme.red("FAIL")
        };
        out.push_str(&format!(
            "  last check: attempt #{} {tag} ({})\n",
            last.attempt, last.summary
        ));
    }
    out.push_str(&format!(
        "{}\n",
        theme.dim("Subcommands: /goal pause | /goal resume | /goal clear")
    ));
    out
}

fn clip_chars(s: &str, max_chars: usize) -> String {
    let trimmed = s.trim();
    if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn parses_goal_subcommands_quoted_verify_flags_and_rejects_invalid() {
        assert_eq!(parse_goal_command("").unwrap(), GoalCommand::Status);
        assert_eq!(parse_goal_command("status").unwrap(), GoalCommand::Status);
        assert_eq!(parse_goal_command("pause").unwrap(), GoalCommand::Pause);
        assert_eq!(
            parse_goal_command("resume").unwrap(),
            GoalCommand::Resume {
                allow_command: false
            }
        );
        assert_eq!(
            parse_goal_command("resume --allow-command").unwrap(),
            GoalCommand::Resume {
                allow_command: true
            }
        );
        assert_eq!(parse_goal_command("clear").unwrap(), GoalCommand::Clear);

        let cmd = parse_goal_command(
            r#"--verify "cargo test --lib" --max-turns 5 --max-tokens 25k --timeout 60 Fix parser bugs"#,
        )
        .unwrap();
        assert_eq!(
            cmd,
            GoalCommand::Start {
                objective: "Fix parser bugs".into(),
                verifier: GoalVerifier::Command {
                    command: "cargo test --lib".into(),
                    timeout_secs: 60,
                },
                max_turns: 5,
                max_tokens: Some(25_000),
            }
        );

        let rev = parse_goal_command("--reviewer=tester Harden error paths").unwrap();
        assert_eq!(
            rev,
            GoalCommand::Start {
                objective: "Harden error paths".into(),
                verifier: GoalVerifier::Reviewer {
                    profile: "tester".into(),
                },
                max_turns: DEFAULT_GOAL_MAX_TURNS,
                max_tokens: None,
            }
        );

        // Default verifier is the reviewer profile.
        let def = parse_goal_command("Clean up dead code").unwrap();
        assert_eq!(
            def,
            GoalCommand::Start {
                objective: "Clean up dead code".into(),
                verifier: GoalVerifier::Reviewer {
                    profile: "reviewer".into(),
                },
                max_turns: DEFAULT_GOAL_MAX_TURNS,
                max_tokens: None,
            }
        );

        // Rejects conflicting verifiers, empty objective, and invalid budgets.
        assert!(parse_goal_command("--verify 'true' --reviewer Fix it").is_err());
        assert!(parse_goal_command("--verify 'true'").is_err());
        assert!(parse_goal_command("--max-turns 0 Fix it").is_err());
        assert!(parse_goal_command("--max-tokens 0 Fix it").is_err());
        assert!(parse_goal_command("--verify \"unterminated Fix it").is_err());
    }

    #[test]
    fn reviewer_verdict_parser_is_strict_and_fail_closed() {
        assert!(parse_reviewer_verdict("All checks look good.\nVERDICT: PASS").0);
        assert!(parse_reviewer_verdict("Solid fix.\n**VERDICT: PASS**").0);
        assert!(parse_reviewer_verdict("`verdict: pass`").0);

        assert!(!parse_reviewer_verdict("Missing edge case in foo.rs:12\nVERDICT: FAIL").0);
        // Mentioning PASS in prose without an explicit VERDICT line must fail closed.
        assert!(!parse_reviewer_verdict("The tests should PASS once you fix bar.rs.").0);
        assert!(!parse_reviewer_verdict("").0);
        // Last verdict line wins if earlier prose quotes PASS.
        assert!(!parse_reviewer_verdict("VERDICT: PASS\nActually found bug:\nVERDICT: FAIL").0);
    }

    #[tokio::test]
    async fn command_verifier_passes_fails_and_kills_timed_out_process_group() {
        let dir = tempdir().unwrap();

        let pass = run_command_verifier(dir.path(), "printf 'ok\\n'", 5, std::future::pending())
            .await
            .unwrap();
        assert!(matches!(pass, CommandVerifyOutcome::Passed { .. }));

        let fail = run_command_verifier(
            dir.path(),
            "printf 'bad\\n' >&2; exit 3",
            5,
            std::future::pending(),
        )
        .await
        .unwrap();
        match fail {
            CommandVerifyOutcome::Failed { summary, output } => {
                assert_eq!(summary, "exit 3");
                assert!(output.contains("bad"));
            }
            other => panic!("expected Failed, got {other:?}"),
        }

        // Timeout kills spawned descendants cleanly.
        let timed = run_command_verifier(
            dir.path(),
            "(sleep 2; touch survived_verify) & wait",
            1,
            std::future::pending(),
        )
        .await
        .unwrap();
        assert!(matches!(timed, CommandVerifyOutcome::Failed { .. }));
        tokio::time::sleep(Duration::from_millis(1200)).await;
        assert!(!dir.path().join("survived_verify").exists());
    }
}
