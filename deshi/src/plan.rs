//! Structured plan mode exit (`exit_plan_mode`), interactive approval/editing,
//! and approved-plan persistence.
//!
//! While [`crate::config::PermissionMode::Plan`] blocks mutating tools, the model
//! can call the `exit_plan_mode` meta-tool to present a concrete plan and ordered
//! steps. The user may approve (switching to `accept-edits` or `auto`), edit the
//! plan in `$VISUAL`/`$EDITOR` before approving, or request revisions while staying
//! in plan mode. Approved plans are kept in conversation context and persisted in
//! [`crate::session::SessionStore`].

use crate::config::PermissionMode;
use crate::runner::{ToolDefinition, ToolFunctionDef};
use crate::ui::Theme;
use anyhow::{Context, Result, anyhow};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::Command;
use uuid::Uuid;

pub const EXIT_PLAN_TOOL_NAME: &str = "exit_plan_mode";

/// Structured plan submitted by the model via `exit_plan_mode`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PlanProposal {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub plan: String,
    #[serde(default)]
    pub steps: Vec<String>,
    /// Suggested post-approval permission mode (`"accept-edits"` or `"auto"`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_mode: Option<String>,
}

/// User-approved plan stored on the agent and persisted in the session log.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApprovedPlan {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    pub plan: String,
    #[serde(default)]
    pub steps: Vec<String>,
    /// Permission mode activated upon approval (`"accept-edits"` or `"auto"`).
    pub mode: String,
    pub approved_at: DateTime<Utc>,
}

/// Outcome of interactive or programmatic plan review.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PlanDecision {
    Approve {
        mode: PermissionMode,
        plan: String,
        steps: Vec<String>,
    },
    Revise {
        feedback: Option<String>,
    },
}

/// Tool schema exposed to the model while in `PermissionMode::Plan`.
pub fn exit_plan_mode_tool_definition() -> ToolDefinition {
    ToolDefinition {
        tool_type: "function".into(),
        function: ToolFunctionDef {
            name: EXIT_PLAN_TOOL_NAME.into(),
            description: "Present a concrete implementation plan to the user for approval and exit plan mode. Call this after exploring the codebase when you are ready for the user to approve or edit the plan and switch to accept-edits or auto mode.".into(),
            parameters: json!({
                "type": "object",
                "properties": {
                    "title": {
                        "type": "string",
                        "description": "Short descriptive title for the plan"
                    },
                    "plan": {
                        "type": "string",
                        "description": "Concrete markdown implementation plan covering files to modify, design choices, and verification"
                    },
                    "steps": {
                        "type": "array",
                        "items": { "type": "string" },
                        "description": "Ordered list of concrete implementation steps"
                    },
                    "suggested_mode": {
                        "type": "string",
                        "enum": ["accept-edits", "auto"],
                        "description": "Recommended permission mode once the user approves (defaults to accept-edits)"
                    }
                },
                "required": ["plan"]
            }),
        },
    }
}

/// Concise system/turn reminder attached when plan mode is active (without mutating
/// the frozen system prompt prefix).
pub fn plan_mode_turn_hint() -> &'static str {
    "[Plan mode active: read-only tools only. Explore the codebase, then call `exit_plan_mode` with a concrete `plan` and `steps` for user approval before making edits.]"
}

/// Parses and validates arguments passed to `exit_plan_mode`.
pub fn parse_plan_proposal(args: &Value) -> Result<PlanProposal> {
    let raw_plan = args
        .get("plan")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| anyhow!("exit_plan_mode requires a non-empty 'plan' string"))?;

    let title = args
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let explicit_steps: Vec<String> = args
        .get("steps")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default();

    let steps = if explicit_steps.is_empty() {
        extract_plan_steps(raw_plan)
    } else {
        explicit_steps
    };

    let suggested_mode = args
        .get("suggested_mode")
        .and_then(Value::as_str)
        .and_then(|s| match s.trim().to_ascii_lowercase().as_str() {
            "auto" => Some("auto".to_string()),
            "accept-edits" | "accept_edits" | "edits" => Some("accept-edits".to_string()),
            _ => None,
        });

    Ok(PlanProposal {
        title,
        plan: raw_plan.to_string(),
        steps,
        suggested_mode,
    })
}

/// Extracts ordered or task-list steps from markdown plan text when explicit `steps`
/// were not provided (or after the user edits the plan in `$EDITOR`).
pub fn extract_plan_steps(markdown: &str) -> Vec<String> {
    let mut steps = Vec::new();
    for raw in markdown.lines() {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        // Match markdown task list `- [ ] ...` or `* [ ] ...`
        if let Some(rest) = trimmed
            .strip_prefix("- [ ] ")
            .or_else(|| trimmed.strip_prefix("* [ ] "))
            .or_else(|| trimmed.strip_prefix("- [x] "))
            .or_else(|| trimmed.strip_prefix("- [X] "))
        {
            let text = rest.trim();
            if !text.is_empty() {
                steps.push(text.to_string());
                if steps.len() >= 20 {
                    break;
                }
            }
            continue;
        }
        // Match numbered list `1. ...` or `1) ...`
        let digits_len = trimmed.bytes().take_while(|b| b.is_ascii_digit()).count();
        if digits_len > 0 {
            let after_num = &trimmed[digits_len..];
            if let Some(rest) = after_num
                .strip_prefix(". ")
                .or_else(|| after_num.strip_prefix(") "))
            {
                let text = rest.trim();
                if !text.is_empty() {
                    steps.push(text.to_string());
                    if steps.len() >= 20 {
                        break;
                    }
                }
            }
        }
    }
    steps
}

/// Compact one-line summary for tool call headers.
pub fn summarize_plan_proposal(args: &Value) -> String {
    let title = args
        .get("title")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let step_count = args
        .get("steps")
        .and_then(Value::as_array)
        .map(|a| a.len())
        .unwrap_or(0);
    match (title, step_count) {
        (Some(t), n) if n > 0 => format!("{t} ({n} steps)"),
        (Some(t), _) => t.to_string(),
        (None, n) if n > 0 => format!("{n} steps"),
        (None, _) => "ready for approval".to_string(),
    }
}

/// Renders a readable plan preview box in the terminal.
pub fn render_plan_box(theme: Theme, proposal: &PlanProposal) -> String {
    let header = match &proposal.title {
        Some(t) => format!("╭─ Proposed Plan: {t} ─"),
        None => "╭─ Proposed Plan ─".to_string(),
    };
    let mut out = String::new();
    out.push('\n');
    out.push_str(&theme.blue(&header));
    out.push('\n');
    for line in proposal.plan.lines() {
        out.push_str(&format!("│ {line}\n"));
    }
    if !proposal.steps.is_empty() {
        out.push_str(&theme.dim("├─ Steps ─────────\n"));
        for (i, step) in proposal.steps.iter().enumerate() {
            out.push_str(&format!("│ {}. {step}\n", i + 1));
        }
    }
    let suggested = proposal.suggested_mode.as_deref().unwrap_or("accept-edits");
    out.push_str(&theme.blue(&format!("╰─ suggested mode: {suggested} ─\n")));
    out
}

/// Formats an approved plan block to keep in conversation context after exiting plan mode.
pub fn format_approved_plan_context(approved: &ApprovedPlan) -> String {
    let mut out = String::new();
    out.push_str(&format!("<approved_plan mode=\"{}\">\n", approved.mode));
    if let Some(title) = &approved.title {
        out.push_str(&format!("# {title}\n\n"));
    }
    out.push_str(approved.plan.trim());
    out.push('\n');
    if !approved.steps.is_empty() {
        out.push_str("\n## Approved Steps\n");
        for (i, step) in approved.steps.iter().enumerate() {
            out.push_str(&format!("{}. {step}\n", i + 1));
        }
    }
    out.push_str("</approved_plan>");
    out
}

/// Parses a target execution mode string for `/plan approve [accept-edits|auto]`.
pub fn parse_approval_mode(arg: &str, fallback: Option<&str>) -> Result<PermissionMode> {
    let raw = arg.trim();
    let chosen = if raw.is_empty() {
        fallback.unwrap_or("accept-edits")
    } else {
        raw
    };
    match chosen.to_ascii_lowercase().as_str() {
        "accept-edits" | "accept_edits" | "edits" | "a" => Ok(PermissionMode::AcceptEdits),
        "auto" | "y" => Ok(PermissionMode::Auto),
        other => Err(anyhow!(
            "Invalid approval mode '{other}'. Expected 'accept-edits' or 'auto'."
        )),
    }
}

/// Interactive terminal prompt allowing the user to approve (switching to `accept-edits`
/// or `auto`), edit the plan in `$VISUAL`/`$EDITOR`, or stay in plan mode with feedback.
pub fn prompt_plan_approval(theme: Theme, initial: &PlanProposal) -> PlanDecision {
    let mut current = initial.clone();
    loop {
        print!("{}", render_plan_box(theme, &current));
        let prefer_auto = current.suggested_mode.as_deref() == Some("auto");
        let prompt = if prefer_auto {
            "Approve plan? [a]ccept-edits / [Y] auto / [e]dit in $EDITOR / [n] stay in plan (or type revision feedback): "
        } else {
            "Approve plan? [A]ccept-edits / [y] auto / [e]dit in $EDITOR / [n] stay in plan (or type revision feedback): "
        };
        print!("{}", theme.cyan(prompt));
        let _ = std::io::stdout().flush();

        let mut line = String::new();
        if std::io::stdin().read_line(&mut line).is_err() {
            return PlanDecision::Revise { feedback: None };
        }
        let trimmed = line.trim();
        let lower = trimmed.to_ascii_lowercase();
        match lower.as_str() {
            "" => {
                let mode = if prefer_auto {
                    PermissionMode::Auto
                } else {
                    PermissionMode::AcceptEdits
                };
                return PlanDecision::Approve {
                    mode,
                    plan: current.plan,
                    steps: current.steps,
                };
            }
            "a" | "accept" | "accept-edits" | "accept_edits" => {
                return PlanDecision::Approve {
                    mode: PermissionMode::AcceptEdits,
                    plan: current.plan,
                    steps: current.steps,
                };
            }
            "y" | "yes" | "auto" => {
                return PlanDecision::Approve {
                    mode: PermissionMode::Auto,
                    plan: current.plan,
                    steps: current.steps,
                };
            }
            "e" | "edit" => match edit_plan_in_editor(&current.plan) {
                Ok(edited) => {
                    let trimmed_edit = edited.trim();
                    if trimmed_edit.is_empty() {
                        println!(
                            "{}",
                            theme.yellow("plan edit was empty; keeping previous plan text")
                        );
                    } else {
                        current.plan = trimmed_edit.to_string();
                        let extracted = extract_plan_steps(&current.plan);
                        if !extracted.is_empty() {
                            current.steps = extracted;
                        }
                    }
                }
                Err(e) => {
                    println!("{} {e}", theme.yellow("plan editor:"));
                }
            },
            "n" | "no" | "cancel" | "stay" => {
                return PlanDecision::Revise { feedback: None };
            }
            _ => {
                return PlanDecision::Revise {
                    feedback: Some(trimmed.to_string()),
                };
            }
        }
    }
}

struct TempFileGuard(PathBuf);

impl Drop for TempFileGuard {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Opens the plan markdown in `$VISUAL` or `$EDITOR` (falling back to `vi`) using an
/// RAII temp file guard so the temp file is always removed even on spawn failure.
pub fn edit_plan_in_editor(plan: &str) -> Result<String> {
    let editor = std::env::var("VISUAL")
        .ok()
        .filter(|s| !s.trim().is_empty())
        .or_else(|| std::env::var("EDITOR").ok().filter(|s| !s.trim().is_empty()))
        .unwrap_or_else(|| "vi".to_string());
    edit_plan_in_editor_with_cmd(plan, &editor)
}

pub fn edit_plan_in_editor_with_cmd(plan: &str, editor_cmd: &str) -> Result<String> {
    let parts = split_command(editor_cmd);
    let (program, args) = parts
        .split_first()
        .ok_or_else(|| anyhow!("Empty editor command"))?;

    let path = std::env::temp_dir().join(format!("deshi-plan-{}.md", Uuid::new_v4().simple()));
    let mut opts = fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let mut f = opts
        .open(&path)
        .with_context(|| format!("failed to create temporary plan file {}", path.display()))?;
    let _guard = TempFileGuard(path.clone());
    f.write_all(plan.as_bytes())
        .with_context(|| format!("failed to write temporary plan file {}", path.display()))?;
    f.flush()?;
    drop(f);

    let status = Command::new(program)
        .args(args)
        .arg(&path)
        .status()
        .with_context(|| format!("failed to launch editor '{program}'"))?;
    if !status.success() {
        return Err(anyhow!("editor '{program}' exited with status {status}"));
    }
    let edited = fs::read_to_string(&path)
        .with_context(|| format!("failed to read edited plan file {}", path.display()))?;
    Ok(edited)
}

fn split_command(cmd: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut quote: Option<char> = None;
    let mut escape = false;
    for ch in cmd.chars() {
        if escape {
            cur.push(ch);
            escape = false;
            continue;
        }
        match quote {
            Some(q) if ch == q => quote = None,
            Some(q) => {
                if q == '"' && ch == '\\' {
                    escape = true;
                } else {
                    cur.push(ch);
                }
            }
            None => match ch {
                '\\' => escape = true,
                '\'' | '"' => quote = Some(ch),
                c if c.is_whitespace() => {
                    if !cur.is_empty() {
                        out.push(std::mem::take(&mut cur));
                    }
                }
                c => cur.push(c),
            },
        }
    }
    if !cur.is_empty() {
        out.push(cur);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proposal_extracts_steps_and_formats_approved_context() {
        let args = json!({
            "title": "Add Plan Exit",
            "plan": "## Approach\n1. Add src/plan.rs\n2. Wire exit_plan_mode in agent.rs\n3. Run cargo test",
            "suggested_mode": "auto"
        });
        let prop = parse_plan_proposal(&args).unwrap();
        assert_eq!(prop.title.as_deref(), Some("Add Plan Exit"));
        assert_eq!(prop.suggested_mode.as_deref(), Some("auto"));
        assert_eq!(
            prop.steps,
            vec![
                "Add src/plan.rs",
                "Wire exit_plan_mode in agent.rs",
                "Run cargo test"
            ]
        );

        let approved = ApprovedPlan {
            title: prop.title.clone(),
            plan: prop.plan.clone(),
            steps: prop.steps.clone(),
            mode: "auto".into(),
            approved_at: Utc::now(),
        };
        let ctx = format_approved_plan_context(&approved);
        assert!(ctx.contains("<approved_plan mode=\"auto\">"));
        assert!(ctx.contains("# Add Plan Exit"));
        assert!(ctx.contains("1. Add src/plan.rs"));
        assert!(ctx.contains("</approved_plan>"));
    }

    #[test]
    fn rejects_empty_plan_and_cleans_up_temp_file_on_editor_failure() {
        assert!(parse_plan_proposal(&json!({"plan": "   "})).is_err());

        let before: std::collections::HashSet<_> = fs::read_dir(std::env::temp_dir())
            .unwrap()
            .filter_map(|e| e.ok().map(|x| x.file_name()))
            .filter(|n| n.to_string_lossy().starts_with("deshi-plan-"))
            .collect();

        let err = edit_plan_in_editor_with_cmd("initial plan", "/nonexistent/deshi-no-editor-bin");
        assert!(err.is_err());

        let after: std::collections::HashSet<_> = fs::read_dir(std::env::temp_dir())
            .unwrap()
            .filter_map(|e| e.ok().map(|x| x.file_name()))
            .filter(|n| n.to_string_lossy().starts_with("deshi-plan-"))
            .collect();
        assert_eq!(before, after, "temp plan file must be cleaned up on error");
    }
}
