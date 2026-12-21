use crate::events::ToolStatus;
use crate::jobs::{JOB_POLL, JOB_STOP, ShellProcessGroup, shell_command};
use crate::config::PermissionMode;
use crate::dojo::DojoBus;
use crate::runner::{ToolDefinition, ToolFunctionDef};
use crate::ui::{Theme, render_unified_diff};
use anyhow::{Result, anyhow};
use globset::Glob;
use ignore::WalkBuilder;
use regex::Regex;
use serde_json::{Value, json};
use crate::spill::{OutputCapture, SpillWriter};
use crate::web_fetch::{self, WEB_FETCH};
use std::collections::HashSet;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::io::AsyncReadExt;

const MAX_GLOB_RESULTS: usize = 200;
const MAX_GREP_FILE_BYTES: usize = 2 * 1024 * 1024;
const GREP_BINARY_PREFIX_BYTES: usize = 8 * 1024;
const MAX_OUTLINE_SYMBOLS: usize = 150;

/// Context-scaled tool output budgets so smaller local windows (`<= 16k`) aren't swamped
/// by a single file read or test dump, while larger windows (`32k–100k`) get more room.
#[derive(Debug, Clone, Copy)]
pub struct ToolLimits {
    pub read_lines: usize,
    pub read_bytes: usize,
    pub bash_head_bytes: usize,
    pub bash_tail_bytes: usize,
    pub grep_matches: usize,
}

impl ToolLimits {
    pub fn for_context(context_window: u32) -> Self {
        if context_window <= 16_384 {
            Self {
                read_lines: 120,
                read_bytes: 12 * 1024,
                bash_head_bytes: 2 * 1024,
                bash_tail_bytes: 4 * 1024,
                grep_matches: 60,
            }
        } else {
            Self {
                read_lines: 250,
                read_bytes: 24 * 1024,
                bash_head_bytes: 4 * 1024,
                bash_tail_bytes: 8 * 1024,
                grep_matches: 100,
            }
        }
    }
}

impl Default for ToolLimits {
    fn default() -> Self {
        Self::for_context(32_768)
    }
}

/// Core local-model-friendly tool definitions.
pub fn tool_definitions(
    include_dojo_bus: bool,
    include_session_tools: bool,
    include_mcp_search: bool,
) -> Vec<ToolDefinition> {
    let mut bash_properties = json!({
        "command": { "type": "string", "description": "Shell command to execute" },
        "timeout_secs": { "type": "integer", "description": "Foreground timeout in seconds (default 60, max 3600)" }
    });
    if include_session_tools {
        bash_properties["background"] = json!({
            "type": "boolean",
            "description": "Start a background job with no foreground timeout and return its job ID"
        });
        bash_properties["fresh"] = json!({
            "type": "boolean",
            "description": "Use a fresh shell in the workspace instead of the persistent session shell"
        });
    }
    let mut defs = vec![
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: WEB_FETCH.into(),
                description: "Fetch a public web page or document URL and return bounded plain text.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": { "url": { "type": "string", "description": "Public HTTP(S) URL" } },
                    "required": ["url"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "outline".into(),
                description: "List functions, types, methods, or headings with 1-based line numbers in a file. Use first on large files to locate exact line ranges before calling read.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string", "description": "Relative or absolute path to file" }
                    },
                    "required": ["path"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "read".into(),
                description: "Read a file with 1-based line numbers. Use offset and limit for large files.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string", "description": "Relative or absolute path to file" },
                        "offset": { "type": "integer", "description": "1-based starting line (default 1)" },
                        "limit": { "type": "integer", "description": "Max lines to read" }
                    },
                    "required": ["path"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "edit".into(),
                description: "Replace text in a file. Supports either single (old_string/new_string) or atomic batch (`edits` array) with optional start_line/end_line anchors.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string", "description": "Path to file" },
                        "old_string": { "type": "string", "description": "Exact text to replace (for single edit)" },
                        "new_string": { "type": "string", "description": "Replacement text (for single edit)" },
                        "replace_all": { "type": "boolean", "description": "Replace every occurrence (default false)" },
                        "start_line": { "type": "integer", "description": "Optional 1-based start line anchor" },
                        "end_line": { "type": "integer", "description": "Optional 1-based inclusive end line anchor" },
                        "edits": {
                            "type": "array",
                            "description": "Optional list of edits to apply sequentially to this file",
                            "items": {
                                "type": "object",
                                "properties": {
                                    "old_string": { "type": "string" },
                                    "new_string": { "type": "string" },
                                    "replace_all": { "type": "boolean" },
                                    "start_line": { "type": "integer" },
                                    "end_line": { "type": "integer" }
                                },
                                "required": ["old_string", "new_string"]
                            }
                        }
                    },
                    "required": ["path"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "write".into(),
                description: "Create a new file or overwrite an existing file with full content.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "path": { "type": "string", "description": "Path to file" },
                        "content": { "type": "string", "description": "Full file content" }
                    },
                    "required": ["path", "content"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "bash".into(),
                description: if include_session_tools {
                    "Run a shell command in the persistent shell.".into()
                } else {
                    "Execute a shell command in the workspace directory.".into()
                },
                parameters: json!({
                    "type": "object",
                    "properties": bash_properties,
                    "required": ["command"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "grep".into(),
                description: "Search files for a regex pattern (respects .gitignore).".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "pattern": { "type": "string", "description": "Regular expression pattern" },
                        "path": { "type": "string", "description": "Optional directory or file subpath (default .)" },
                        "glob": { "type": "string", "description": "Optional filename glob filter (e.g. '*.rs')" }
                    },
                    "required": ["pattern"]
                }),
            },
        },
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "glob".into(),
                description: "Find files matching a glob pattern (respects .gitignore).".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "pattern": { "type": "string", "description": "Glob pattern (e.g. '**/*.rs')" },
                        "path": { "type": "string", "description": "Optional base directory (default .)" }
                    },
                    "required": ["pattern"]
                }),
            },
        },
    ];

    if include_session_tools {
        defs.push(ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "explore".into(),
                description: "Run an isolated read-only sub-search (outline/read/grep/glob) to answer a focused codebase question without filling this thread's context.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "question": { "type": "string", "description": "Specific question to answer about the codebase" },
                        "path": { "type": "string", "description": "Optional directory or file focus" }
                    },
                    "required": ["question"]
                }),
            },
        });
        defs.extend([
            (JOB_POLL, "Read new output and the status of a background shell job."),
            (JOB_STOP, "Stop a background shell job and its process group."),
        ].map(|(name, description)| ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: name.into(),
                description: description.into(),
                parameters: json!({
                    "type": "object",
                    "properties": { "job_id": { "type": "integer", "minimum": 1 } },
                    "required": ["job_id"]
                }),
            },
        }));
    }

    if include_mcp_search {
        defs.push(ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "mcp_search".into(),
                description: "Search and activate external MCP tools by keyword when you need one.".into(),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "query": { "type": "string", "description": "Keywords describing the needed MCP tool" }
                    },
                    "required": ["query"]
                }),
            },
        });
    }

    if include_dojo_bus {
        defs.extend([
            ToolDefinition {
                tool_type: "function".into(),
                function: ToolFunctionDef {
                    name: "dojo_panes".into(),
                    description: "List all active panes in Xyntetik Dojo and their current state.".into(),
                    parameters: json!({ "type": "object", "properties": {} }),
                },
            },
            ToolDefinition {
                tool_type: "function".into(),
                function: ToolFunctionDef {
                    name: "dojo_send".into(),
                    description: "Send a message to another Dojo pane by name. Use dojo_delegate for assigning work, with or without waiting for a report.".into(),
                    parameters: json!({
                        "type": "object",
                        "properties": {
                            "pane": { "type": "string", "description": "Target pane name" },
                            "text": { "type": "string", "description": "Plain text message" },
                            "type": { "type": "string", "description": "Optional typed bus message (assign, report, merged, bug)" },
                            "fields": { "type": "object", "description": "Fields for typed message" }
                        },
                        "required": ["pane"]
                    }),
                },
            },
            ToolDefinition {
                tool_type: "function".into(),
                function: ToolFunctionDef {
                    name: "dojo_read".into(),
                    description: "Read recent screen lines from another Dojo pane.".into(),
                    parameters: json!({
                        "type": "object",
                        "properties": {
                            "pane": { "type": "string", "description": "Target pane name" },
                            "lines": { "type": "integer", "description": "Number of lines (default 40)" }
                        },
                        "required": ["pane"]
                    }),
                },
            },
            ToolDefinition {
                tool_type: "function".into(),
                function: ToolFunctionDef {
                    name: "dojo_watch".into(),
                    description: "Ask Dojo to notify this pane when another pane next goes idle, prompts, or exits.".into(),
                    parameters: json!({
                        "type": "object",
                        "properties": {
                            "pane": { "type": "string", "description": "Target pane name" }
                        },
                        "required": ["pane"]
                    }),
                },
            },
            crate::delegate::dojo_delegate_tool_definition(),
        ]);
    }

    defs
}

/// Strictly read-only subset used inside ephemeral `explore` sub-turns.
pub fn explore_tool_definitions() -> Vec<ToolDefinition> {
    filter_tools(
        tool_definitions(false, false, false),
        Some("outline,read,grep,glob"),
        None,
    )
}

pub fn is_mutating_tool(name: &str) -> bool {
    matches!(
        name,
        "edit"
            | "write"
            | "bash"
            | "dojo_send"
            | "dojo_watch"
            | crate::delegate::DOJO_DELEGATE_TOOL_NAME
            | JOB_STOP
            | WEB_FETCH
    ) || name.starts_with("mcp__")
}

/// Returns `true` for Deshi's built-in tools (everything except external MCP tools
/// `mcp__*` and the lazy MCP discovery meta-tool `mcp_search`).
pub fn is_builtin_tool(name: &str) -> bool {
    !name.starts_with("mcp__") && name != "mcp_search"
}

/// Applies `--no-tools`, `--no-builtin-tools`, optional `--tools` allowlist, and
/// `--exclude-tools` denylist (comma-separated, supporting trailing `*` wildcards).
pub fn filter_tools_with_flags(
    defs: Vec<ToolDefinition>,
    no_tools: bool,
    no_builtin_tools: bool,
    allow_csv: Option<&str>,
    exclude_csv: Option<&str>,
) -> Vec<ToolDefinition> {
    if no_tools {
        return Vec::new();
    }
    let stage = if no_builtin_tools {
        defs.into_iter()
            .filter(|d| !is_builtin_tool(&d.function.name))
            .collect()
    } else {
        defs
    };
    filter_tools(stage, allow_csv, exclude_csv)
}

/// Applies optional `--tools` allowlist and `--exclude-tools` denylist (comma-separated,
/// supporting trailing `*` wildcards such as `mcp__demo__*`).
pub fn filter_tools(
    defs: Vec<ToolDefinition>,
    allow_csv: Option<&str>,
    exclude_csv: Option<&str>,
) -> Vec<ToolDefinition> {
    let allow: Vec<String> = allow_csv
        .map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        })
        .unwrap_or_default();
    let exclude: Vec<String> = exclude_csv
        .map(|s| {
            s.split(',')
                .map(|p| p.trim().to_string())
                .filter(|p| !p.is_empty())
                .collect()
        })
        .unwrap_or_default();

    defs.into_iter()
        .filter(|d| {
            let name = d.function.name.as_str();
            let allowed = allow.is_empty() || allow.iter().any(|p| tool_pattern_matches(p, name));
            let excluded = exclude.iter().any(|p| tool_pattern_matches(p, name));
            allowed && !excluded
        })
        .collect()
}

fn tool_pattern_matches(pattern: &str, name: &str) -> bool {
    if pattern == "*" {
        return true;
    }
    if let Some(prefix) = pattern.strip_suffix('*') {
        name.starts_with(prefix)
    } else {
        name == pattern
    }
}

fn uses_bash_subcommand_scope(program: &str) -> bool {
    matches!(
        program,
        "git" | "cargo" | "npm" | "pnpm" | "swift" | "python3" | "pytest" | "make" | "go"
    )
}

/// Derives a remembered scope for a bash command (e.g. `cargo test` -> `bash(cargo test*)`).
/// Commands with shell syntax require a fresh approval.
pub fn bash_scope_key(command: &str) -> Option<String> {
    if command.contains('\n') {
        return None;
    }
    let trimmed = command.trim();
    if trimmed.is_empty()
        || trimmed.chars().any(|c| {
            !c.is_ascii_alphanumeric() && !matches!(c, ' ' | '\t' | '-' | '_' | '/' | '.' | ':')
        })
    {
        return None;
    }
    let tokens: Vec<&str> = trimmed.split_whitespace().collect();
    if tokens.is_empty() {
        return None;
    }
    let first = tokens[0];
    let prefix = if tokens.len() >= 2
        && uses_bash_subcommand_scope(first)
        && !tokens[1].starts_with('-')
    {
        format!("{first} {}", tokens[1])
    } else {
        first.to_string()
    };
    Some(format!("bash({prefix}*)"))
}

pub(crate) fn describe_bash_scope(scope: &str) -> Option<String> {
    let prefix = scope.strip_prefix("bash(")?.strip_suffix("*)")?;
    let coverage = if let Some((program, subcommand)) = prefix.split_once(' ') {
        format!("first word exactly {program:?}, second word exactly {subcommand:?}, any later arguments")
    } else if uses_bash_subcommand_scope(prefix) {
        format!("first word exactly {prefix:?}, second word absent or starting with '-', any later arguments")
    } else {
        format!("first word exactly {prefix:?}, any arguments")
    };
    Some(format!(
        "Session scope {scope}: {coverage}. Shell syntax requires separate approval."
    ))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionDecision {
    Allow,
    Ask,
    Deny(&'static str),
}

pub fn evaluate_permission(
    mode: PermissionMode,
    session_allowed_tools: &HashSet<String>,
    session_allowed_scopes: &HashSet<String>,
    tool_name: &str,
    args: &Value,
    closure_synthesized: bool,
) -> PermissionDecision {
    let mutating = if tool_name == crate::memory::MEMORY_TOOL_NAME {
        crate::memory::is_mutating_memory_action(args)
    } else {
        is_mutating_tool(tool_name)
    };
    if !mutating && !(mode == PermissionMode::AutoReview && tool_name.starts_with("lsp_")) {
        return PermissionDecision::Allow;
    }
    if mode == PermissionMode::Plan {
        return PermissionDecision::Deny("blocked in plan (read-only) mode");
    }
    if closure_synthesized {
        return PermissionDecision::Ask;
    }
    if session_allowed_tools.contains(tool_name) {
        return PermissionDecision::Allow;
    }
    if tool_name == "bash" {
        if let Some(cmd) = args.get("command").and_then(Value::as_str) {
            if let Some(scope) = bash_scope_key(cmd) {
                if session_allowed_scopes.contains(&scope) {
                    return PermissionDecision::Allow;
                }
            }
        }
    }
    if tool_name.starts_with("mcp__") {
        if let Some(rest) = tool_name.strip_prefix("mcp__") {
            if let Some((server, _)) = rest.split_once("__") {
                let scope = format!("mcp__{server}__*");
                if session_allowed_scopes.contains(&scope) {
                    return PermissionDecision::Allow;
                }
            }
        }
    }
    match mode {
        PermissionMode::Plan => PermissionDecision::Deny("blocked in plan mode"),
        PermissionMode::Manual | PermissionMode::AutoReview => PermissionDecision::Ask,
        PermissionMode::AcceptEdits => {
            if matches!(tool_name, "edit" | "write" | crate::memory::MEMORY_TOOL_NAME) {
                PermissionDecision::Allow
            } else {
                PermissionDecision::Ask
            }
        }
        PermissionMode::Auto => PermissionDecision::Allow,
    }
}

pub fn preview_mutating_diff(
    cwd: &Path,
    theme: Theme,
    name: &str,
    args: &Value,
) -> Option<String> {
    preview_mutating_diff_with_dirs(cwd, &[], theme, name, args)
}

pub fn preview_mutating_diff_with_dirs(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    theme: Theme,
    name: &str,
    args: &Value,
) -> Option<String> {
    match name {
        "edit" => {
            let raw_path = args.get("path").and_then(Value::as_str)?;
            let plan = plan_edit(cwd, extra_dirs, args).ok()??;
            Some(render_unified_diff(theme, raw_path, &plan.before, &plan.after))
        }
        "write" => {
            let raw_path = args.get("path").and_then(Value::as_str)?;
            let content = args.get("content").and_then(Value::as_str)?;
            let path = resolve_path_in_dirs(cwd, extra_dirs, raw_path);
            let old = fs::read_to_string(&path).unwrap_or_default();
            Some(render_unified_diff(theme, raw_path, &old, content))
        }
        _ => None,
    }
}

pub struct ToolOutcome {
    pub status: ToolStatus,
    pub output: String,
    pub ui_summary: String,
    pub diff_preview: Option<String>,
}

/// Show every shell word at approval time. Keep terminal controls visible as text.
fn display_command(command: &str) -> String {
    let mut text = String::new();
    for c in command.chars() {
        if crate::decide::shows_as_it_runs(c) {
            text.push(c);
        } else {
            text.extend(c.escape_unicode());
        }
    }
    text
}

pub(crate) fn approval_detail(name: &str, args: &Value, summary: &str) -> String {
    if name != "bash" {
        return summary.to_owned();
    }
    let command = args.get("command").and_then(Value::as_str).unwrap_or("?");
    let text = display_command(command);
    if command.contains('\n') {
        format!("({} lines)\n{text}\n", command.split('\n').count())
    } else {
        text
    }
}

pub fn summarize_tool_args(name: &str, args: &Value) -> String {
    match name {
        "outline" => args
            .get("path")
            .and_then(Value::as_str)
            .unwrap_or("?")
            .to_string(),
        "read" => {
            let p = args.get("path").and_then(Value::as_str).unwrap_or("?");
            match (
                args.get("offset").and_then(Value::as_u64),
                args.get("limit").and_then(Value::as_u64),
            ) {
                (Some(o), Some(l)) => format!("{p} (lines {o}..{})", o + l.saturating_sub(1)),
                (Some(o), None) => format!("{p} (from line {o})"),
                _ => p.to_string(),
            }
        }
        "edit" => {
            let p = args.get("path").and_then(Value::as_str).unwrap_or("?");
            if let Some(arr) = args.get("edits").and_then(Value::as_array) {
                format!("{p} ({} edits)", arr.len())
            } else {
                p.to_string()
            }
        }
        "write" => args
            .get("path")
            .and_then(Value::as_str)
            .unwrap_or("?")
            .to_string(),
        "bash" => {
            let cmd = args.get("command").and_then(Value::as_str).unwrap_or("?");
            let first = cmd.lines().next().unwrap_or(cmd);
            display_command(&clip_with_ellipsis(first, 80))
        }
        JOB_POLL | JOB_STOP => args
            .get("job_id")
            .and_then(Value::as_u64)
            .map(|id| format!("job {id}"))
            .unwrap_or_default(),
        WEB_FETCH => args.get("url").and_then(Value::as_str)
            .map(|url| clip_with_ellipsis(url, 80)).unwrap_or_default(),
        crate::question::ASK_USER_TOOL_NAME => args
            .get("question")
            .and_then(Value::as_str)
            .map(|q| crate::question::sanitize_picker_text(q, 80))
            .unwrap_or_default(),
        "grep" => {
            let pat = args.get("pattern").and_then(Value::as_str).unwrap_or("?");
            let path = args.get("path").and_then(Value::as_str).unwrap_or(".");
            format!("/{pat}/ in {path}")
        }
        "glob" => args
            .get("pattern")
            .and_then(Value::as_str)
            .unwrap_or("*")
            .to_string(),
        "explore" => {
            let q = args.get("question").and_then(Value::as_str).unwrap_or("?");
            let clipped: String = q.chars().take(72).collect();
            clipped
        }
        "mcp_search" => args
            .get("query")
            .and_then(Value::as_str)
            .unwrap_or("*")
            .to_string(),
        "dojo_send" | "dojo_read" | "dojo_watch" => args
            .get("pane")
            .and_then(Value::as_str)
            .unwrap_or("?")
            .to_string(),
        crate::delegate::DOJO_DELEGATE_TOOL_NAME => {
            let pane = args.get("pane").and_then(Value::as_str).unwrap_or("?");
            let item = args.get("item").and_then(Value::as_str).unwrap_or("");
            if item.is_empty() {
                pane.to_string()
            } else {
                format!("{pane} · {}", clip_with_ellipsis(item, 48))
            }
        }
        "dojo_panes" => String::new(),
        "memory" => {
            let action = args.get("action").and_then(Value::as_str).unwrap_or("?");
            let detail = args
                .get("id")
                .and_then(Value::as_str)
                .or_else(|| args.get("name").and_then(Value::as_str))
                .or_else(|| args.get("query").and_then(Value::as_str));
            match detail.map(str::trim).filter(|s| !s.is_empty()) {
                Some(d) => format!("{action} {}", clip_with_ellipsis(d, 60)),
                None => action.to_string(),
            }
        }
        _ => String::new(),
    }
}

pub async fn execute_tool(
    cwd: &Path,
    theme: Theme,
    dojo: &DojoBus,
    limits: ToolLimits,
    stream_bash_live: bool,
    name: &str,
    raw_args: &str,
) -> ToolOutcome {
    execute_tool_with_dirs(cwd, &[], theme, dojo, limits, stream_bash_live, name, raw_args).await
}

pub async fn execute_tool_with_dirs(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    theme: Theme,
    dojo: &DojoBus,
    limits: ToolLimits,
    stream_bash_live: bool,
    name: &str,
    raw_args: &str,
) -> ToolOutcome {
    execute_tool_with_spill(cwd, extra_dirs, theme, dojo, limits, stream_bash_live, name, raw_args, None).await
}

pub(crate) async fn execute_tool_with_spill(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    theme: Theme,
    dojo: &DojoBus,
    limits: ToolLimits,
    stream_bash_live: bool,
    name: &str,
    raw_args: &str,
    spill_dir: Option<&Path>,
) -> ToolOutcome {
    let args: Value = match serde_json::from_str(raw_args) {
        Ok(v) => v,
        Err(e) => {
            return ToolOutcome {
                status: ToolStatus::Invalid,
                output: format!("Invalid JSON arguments for tool '{name}': {e}"),
                ui_summary: format!("invalid JSON args: {e}"),
                diff_preview: None,
            };
        }
    };

    let res = match name {
        "outline" => tool_outline(cwd, extra_dirs, &args),
        "read" => tool_read(cwd, extra_dirs, limits, &args),
        "edit" => tool_edit(cwd, extra_dirs, theme, &args),
        "write" => tool_write(cwd, extra_dirs, theme, &args),
        "bash" => tool_bash(cwd, theme, limits, stream_bash_live, &args, spill_dir).await,
        WEB_FETCH => web_fetch::execute(&args, limits).await,
        "grep" => tool_grep_with_spill(cwd, extra_dirs, limits, &args, spill_dir),
        "glob" => tool_glob(cwd, extra_dirs, &args),
        "dojo_panes" => tool_dojo_panes(dojo).await,
        "dojo_send" => tool_dojo_send(dojo, &args).await,
        "dojo_read" => tool_dojo_read(dojo, &args).await,
        "dojo_watch" => tool_dojo_watch(dojo, &args).await,
        other => Err(anyhow!("Unknown tool '{other}'")),
    };

    match res {
        Ok(outcome) => outcome,
        Err(e) => ToolOutcome {
            status: ToolStatus::Failed,
            output: format!("Error in {name}: {e}"),
            ui_summary: format!("{e}"),
            diff_preview: None,
        },
    }
}

pub(crate) fn resolve_path_in_dirs(cwd: &Path, extra_dirs: &[PathBuf], raw: &str) -> PathBuf {
    let p = Path::new(raw);
    if p.is_absolute() {
        return p.to_path_buf();
    }
    let primary = cwd.join(p);
    if primary.exists() {
        return primary;
    }
    for dir in extra_dirs {
        let direct = dir.join(p);
        if direct.exists() {
            return direct;
        }
        if let Some(base) = dir.file_name().and_then(|s| s.to_str()) {
            if raw == base {
                return dir.clone();
            }
            if let Some(rest) = raw.strip_prefix(base).and_then(|r| r.strip_prefix('/')) {
                let prefixed = dir.join(rest);
                if prefixed.exists() || dir.is_dir() {
                    return prefixed;
                }
            }
        }
    }
    primary
}

fn display_path_for_workspace(cwd: &Path, extra_dirs: &[PathBuf], path: &Path) -> String {
    if let Ok(rel) = path.strip_prefix(cwd) {
        return rel.display().to_string();
    }
    for dir in extra_dirs {
        if let Ok(rel) = path.strip_prefix(dir) {
            let base = dir.file_name().and_then(|s| s.to_str()).unwrap_or("");
            let unique_base = !base.is_empty()
                && extra_dirs
                    .iter()
                    .filter(|d| d.file_name().and_then(|s| s.to_str()) == Some(base))
                    .count()
                    == 1;
            if unique_base {
                let candidate = format!("{base}/{}", rel.display());
                if resolve_path_in_dirs(cwd, extra_dirs, &candidate) == path {
                    return candidate;
                }
            }
            return path.display().to_string();
        }
    }
    path.display().to_string()
}

/// Fast, zero-dependency structural outline of source & markdown files with 1-based line numbers.
fn tool_outline(cwd: &Path, extra_dirs: &[PathBuf], args: &Value) -> Result<ToolOutcome> {
    let raw_path = args
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'path'"))?;
    let path = resolve_path_in_dirs(cwd, extra_dirs, raw_path);
    let text = fs::read_to_string(&path)?;
    let ext = path
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();

    let total_lines = text.lines().count();
    let re = match ext.as_str() {
        "rs" => Regex::new(
            r"^\s*(pub(\([^)]*\))?\s+)?(async\s+|unsafe\s+|const\s+)?(fn|struct|enum|trait|impl|mod|type)\s+",
        )?,
        "swift" => Regex::new(
            r"^\s*(public|private|internal|fileprivate|open|static|final|override|\s)*(func|struct|class|enum|protocol|extension|actor|init)\b",
        )?,
        "py" => Regex::new(r"^\s*(async\s+def|def|class)\s+")?,
        "ts" | "tsx" | "js" | "jsx" | "mjs" => Regex::new(
            r"^\s*(export\s+)?(default\s+)?(async\s+)?(function|class|interface|type|enum|const\s+\w+\s*=\s*(async\s+)?\()",
        )?,
        "go" => Regex::new(r"^\s*(func|type)\s+")?,
        "c" | "h" | "cc" | "cpp" | "hpp" => {
            Regex::new(r"^(static\s+|inline\s+|extern\s+|typedef\s+)?(struct|enum|class|union|[\w\*]+\s+[\w\*]+\s*\()")?
        }
        "md" => Regex::new(r"^#{1,4}\s+")?,
        _ => Regex::new(
            r"^\s*(pub\s+|export\s+|async\s+)?(fn|func|function|def|class|struct|enum|trait|impl|interface|#{1,3})\s+",
        )?,
    };

    let mut entries = Vec::new();
    let mut truncated = false;
    for (idx, line) in text.lines().enumerate() {
        if re.is_match(line) {
            let trimmed = line.trim_end();
            let clipped = clip_with_ellipsis(trimmed, 140);
            entries.push(format!("{:>4} | {clipped}", idx + 1));
            if entries.len() >= MAX_OUTLINE_SYMBOLS {
                truncated = true;
                break;
            }
        }
    }

    let count = entries.len();
    let mut output = format!("Outline of {raw_path} ({total_lines} lines):\n");
    if entries.is_empty() {
        output.push_str("(no top-level symbols detected; use `read` directly)\n");
    } else {
        output.push_str(&entries.join("\n"));
        output.push('\n');
    }
    if truncated {
        output.push_str(&format!("... [capped at {MAX_OUTLINE_SYMBOLS} symbols]\n"));
    }

    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output,
        ui_summary: format!("{count} symbols ({total_lines} lines)"),
        diff_preview: None,
    })
}

fn tool_read(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    limits: ToolLimits,
    args: &Value,
) -> Result<ToolOutcome> {
    let raw_path = args
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'path'"))?;
    let path = resolve_path_in_dirs(cwd, extra_dirs, raw_path);
    let offset = args
        .get("offset")
        .and_then(Value::as_u64)
        .unwrap_or(1)
        .max(1) as usize;
    let limit = args
        .get("limit")
        .and_then(Value::as_u64)
        .map(|n| (n as usize).clamp(1, 1000))
        .unwrap_or(limits.read_lines);

    if !path.exists() && path.file_name().and_then(|n| n.to_str()).is_some_and(|s| s.starts_with("output-"))
        && path.parent().is_some_and(|p| p.extension().is_some_and(|e| e == "outputs")) {
        anyhow::bail!("Full output unavailable. The file may have expired at the session limit. Use the retained preview.");
    }
    let text = fs::read_to_string(&path)?;
    let lines: Vec<&str> = text.lines().collect();
    let total = lines.len();
    if offset > total && total > 0 {
        return Ok(ToolOutcome {
            status: ToolStatus::Success,
            output: format!("File {raw_path} has {total} lines (offset {offset} is past EOF)."),
            ui_summary: format!("0 lines (EOF at {total})"),
            diff_preview: None,
        });
    }

    let start = offset.saturating_sub(1);
    let mut out = String::new();
    let mut emitted = 0usize;
    let mut truncated_bytes = false;

    for (idx, line) in lines.iter().enumerate().skip(start).take(limit) {
        let prefix = format!("{:>4} | ", idx + 1);
        if out.len() + prefix.len() + line.len() + 1 > limits.read_bytes {
            if emitted == 0 {
                let next = if offset < total {
                    format!(" Next line at offset={}.", offset + 1)
                } else {
                    String::new()
                };
                let note = format!(
                    "[partial line {offset} of {total}, {} bytes. This line exceeds the read limit.{next}]\n",
                    line.len()
                );
                let note = if note.len() + prefix.len() + 5 <= limits.read_bytes {
                    note
                } else {
                    format!("[partial, {} bytes exceed read limit.]\n", line.len())
                };
                let space = limits.read_bytes.saturating_sub(note.len() + prefix.len() + 1);
                let end = line.floor_char_boundary(space);
                let mut output = format!("{note}{prefix}{}\n", &line[..end]);
                output.truncate(output.floor_char_boundary(limits.read_bytes));
                return Ok(ToolOutcome {
                    status: ToolStatus::Success,
                    output,
                    ui_summary: format!("partial line {offset}/{total}"),
                    diff_preview: None,
                });
            }
            truncated_bytes = true;
            break;
        }
        out.push_str(&prefix);
        out.push_str(line);
        out.push('\n');
        emitted += 1;
    }

    let end_line = start + emitted;
    if truncated_bytes || end_line < total {
        out.push_str(&format!(
            "... [showing lines {offset}..{end_line} of {total}; call read with offset={} for more]\n",
            end_line + 1
        ));
    }

    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output: out,
        ui_summary: format!("{emitted}/{total} lines"),
        diff_preview: None,
    })
}

struct EditPlan {
    path: PathBuf,
    raw_path: String,
    before: String,
    after: String,
    count: usize,
    used_fuzzy: bool,
}

fn plan_edit(cwd: &Path, extra_dirs: &[PathBuf], args: &Value) -> Result<Option<EditPlan>> {
    let raw_path = args
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'path'"))?;
    let path = resolve_path_in_dirs(cwd, extra_dirs, raw_path);
    let original = fs::read_to_string(&path)?;

    let edit_specs: Vec<&Value> = if let Some(arr) = args.get("edits").and_then(Value::as_array) {
        if arr.is_empty() {
            return Err(anyhow!("'edits' array must not be empty"));
        }
        arr.iter().collect()
    } else {
        vec![args]
    };

    let mut current = original.clone();
    let mut total_count = 0usize;
    let mut used_fuzzy = false;

    for (idx, spec) in edit_specs.iter().enumerate() {
        let (next, count, fuzzy) = apply_single_edit(&current, raw_path, spec)
            .map_err(|e| {
                if edit_specs.len() > 1 {
                    anyhow!("edit #{} failed: {e}", idx + 1)
                } else {
                    e
                }
            })?;
        current = next;
        total_count += count;
        used_fuzzy |= fuzzy;
    }

    // Only the final bytes determine whether a validated batch changes
    // the file. Individual replacements can cancel one another.
    if current == original {
        return Ok(None);
    }
    Ok(Some(EditPlan {
        path,
        raw_path: raw_path.to_string(),
        before: original,
        after: current,
        count: total_count,
        used_fuzzy,
    }))
}

fn apply_single_edit(content: &str, raw_path: &str, args: &Value) -> Result<(String, usize, bool)> {
    let old_string = args
        .get("old_string")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'old_string'"))?;
    let new_string = args
        .get("new_string")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'new_string'"))?;
    let replace_all = args
        .get("replace_all")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    let start_line = args
        .get("start_line")
        .and_then(Value::as_u64)
        .map(|n| n.max(1) as usize);
    let end_line = args
        .get("end_line")
        .and_then(Value::as_u64)
        .map(|n| n.max(1) as usize);

    if old_string.is_empty() {
        return Err(anyhow!("old_string must not be empty"));
    }

    let (region_start, region_end) = line_byte_bounds(content, start_line, end_line);
    let region = &content[region_start..region_end];

    let starts_with_ws = old_string.starts_with([' ', '\t']);
    let matches: Vec<(usize, &str)> = region
        .match_indices(old_string)
        .filter(|(idx, _)| {
            if !starts_with_ws || *idx == 0 {
                return true;
            }
            let prev = region.as_bytes()[idx - 1];
            prev != b' ' && prev != b'\t'
        })
        .collect();

    if !matches.is_empty() {
        if matches.len() > 1 && !replace_all {
            let line_nums: Vec<String> = matches
                .iter()
                .map(|(byte_idx, _)| {
                    (content[..region_start + *byte_idx].matches('\n').count() + 1).to_string()
                })
                .collect();
            return Err(anyhow!(
                "old_string matched {} locations in {raw_path} (lines {}). Include more context, pass start_line/end_line, or set replace_all: true.",
                matches.len(),
                line_nums.join(", ")
            ));
        }
        let mut updated = String::with_capacity(content.len() + new_string.len());
        let mut cursor = 0;
        for &(offset, matched) in &matches {
            let start = region_start + offset;
            updated.push_str(&content[cursor..start]);
            updated.push_str(new_string);
            cursor = start + matched.len();
        }
        updated.push_str(&content[cursor..]);
        return Ok((updated, matches.len(), false));
    }

    if !replace_all {
        if let Some(updated_region) = try_trimmed_line_replace(region, old_string, new_string) {
            let mut updated = String::with_capacity(content.len() + new_string.len());
            updated.push_str(&content[..region_start]);
            updated.push_str(&updated_region);
            updated.push_str(&content[region_end..]);
            return Ok((updated, 1, true));
        }
    }

    // Build a 10-line numbered window around the closest matching line so local models
    // can immediately correct their edit without burning an extra `read` turn.
    let window = closest_mismatch_window(content, old_string);
    Err(anyhow!(
        "old_string not found in {raw_path}. Match exact text/indentation.{window}"
    ))
}

fn closest_mismatch_window(content: &str, old_string: &str) -> String {
    let lines: Vec<&str> = content.lines().collect();
    if lines.is_empty() {
        return String::new();
    }
    let needle = old_string
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("");
    if needle.is_empty() {
        return String::new();
    }

    let anchor_idx = lines
        .iter()
        .position(|l| l.contains(needle))
        .or_else(|| {
            // Fall back to longest token match (>= 4 chars) from the needle line.
            let key = needle
                .split(|c: char| !c.is_alphanumeric() && c != '_')
                .filter(|w| w.len() >= 4)
                .max_by_key(|w| w.len())?;
            lines.iter().position(|l| l.contains(key))
        });

    let Some(center) = anchor_idx else {
        return String::new();
    };
    let start = center.saturating_sub(4);
    let end = (center + 6).min(lines.len());
    let mut snippet = format!("\nClosest lines in file (lines {}..{}):\n", start + 1, end);
    for (i, line) in lines.iter().enumerate().take(end).skip(start) {
        snippet.push_str(&format!("{:>4} | {line}\n", i + 1));
    }
    snippet
}

fn line_byte_bounds(
    content: &str,
    start_line: Option<usize>,
    end_line: Option<usize>,
) -> (usize, usize) {
    if start_line.is_none() && end_line.is_none() {
        return (0, content.len());
    }
    let mut line_starts = vec![0usize];
    for (idx, b) in content.bytes().enumerate() {
        if b == b'\n' {
            line_starts.push(idx + 1);
        }
    }
    let s_idx = start_line
        .unwrap_or(1)
        .saturating_sub(1)
        .min(line_starts.len().saturating_sub(1));
    let start_byte = line_starts[s_idx];
    let end_byte = match end_line {
        Some(el) if el < line_starts.len() => line_starts[el],
        _ => content.len(),
    };
    if start_byte <= end_byte {
        (start_byte, end_byte)
    } else {
        (0, content.len())
    }
}

fn try_trimmed_line_replace(region: &str, old_string: &str, new_string: &str) -> Option<String> {
    let needle: Vec<&str> = old_string.lines().map(str::trim).collect();
    if needle.is_empty() || needle.iter().all(|l| l.is_empty()) {
        return None;
    }
    let hay: Vec<&str> = region.lines().collect();
    if needle.len() > hay.len() {
        return None;
    }

    let mut found = Vec::new();
    for i in 0..=(hay.len() - needle.len()) {
        if hay[i..i + needle.len()]
            .iter()
            .zip(&needle)
            .all(|(h, n)| h.trim() == *n)
        {
            found.push(i);
        }
    }
    if found.len() != 1 {
        return None;
    }

    let idx = found[0];
    let (start, end) = line_byte_bounds(region, Some(idx + 1), Some(idx + needle.len()));
    let matched = &region[start..end];
    let newline = if matched.contains("\r\n") { "\r\n" } else { "\n" };
    let mut result = String::with_capacity(region.len() + new_string.len());
    result.push_str(&region[..start]);
    let replacement = new_string.lines().collect::<Vec<_>>().join(newline);
    result.push_str(&replacement);
    if !new_string.is_empty() && matched.ends_with('\n') {
        result.push_str(newline);
    }
    result.push_str(&region[end..]);
    Some(result)
}

fn tool_edit(cwd: &Path, extra_dirs: &[PathBuf], theme: Theme, args: &Value) -> Result<ToolOutcome> {
    let Some(plan) = plan_edit(cwd, extra_dirs, args)? else {
        return Ok(ToolOutcome {
            status: ToolStatus::Unchanged,
            output: "File unchanged. The replacements produced identical bytes. Nothing was written.".into(),
            ui_summary: "unchanged".into(),
            diff_preview: None,
        });
    };
    fs::write(&plan.path, &plan.after)?;
    let diff_preview = render_unified_diff(theme, &plan.raw_path, &plan.before, &plan.after);
    let note = if plan.used_fuzzy {
        " (matched via whitespace-normalized lines)"
    } else {
        ""
    };

    Ok(ToolOutcome {
        status: ToolStatus::Changed,
        output: format!(
            "Edited {} ({} replacement(s)){}",
            plan.raw_path, plan.count, note
        ),
        ui_summary: format!("updated {} ({} edit){}", plan.raw_path, plan.count, note),
        diff_preview: Some(diff_preview),
    })
}

fn tool_write(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    theme: Theme,
    args: &Value,
) -> Result<ToolOutcome> {
    let raw_path = args
        .get("path")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'path'"))?;
    let content = args
        .get("content")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'content'"))?;

    let path = resolve_path_in_dirs(cwd, extra_dirs, raw_path);
    let (previous, status) = match fs::read_to_string(&path) {
        Ok(old) if old == content => (Some(old), ToolStatus::Rewritten),
        Ok(old) => (Some(old), ToolStatus::Changed),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (None, ToolStatus::Changed),
        Err(_) => (None, ToolStatus::Success),
    };
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    fs::write(&path, content)?;

    let lines = content.lines().count();
    let diff_preview = previous
        .as_deref()
        .map(|old| render_unified_diff(theme, raw_path, old, content));

    let effect = match status {
        ToolStatus::Changed => "Content changed.",
        ToolStatus::Rewritten => "Content unchanged.",
        _ => "Previous content unknown.",
    };
    Ok(ToolOutcome {
        status,
        output: format!("Wrote {raw_path} ({lines} lines, {} bytes). {effect}", content.len()),
        ui_summary: format!("wrote {lines} lines"),
        diff_preview,
    })
}

pub(crate) fn bash_timeout_secs(args: &Value) -> u64 {
    args.get("timeout_secs").and_then(Value::as_u64).unwrap_or(60).clamp(1, 3600)
}

async fn tool_bash(
    cwd: &Path,
    theme: Theme,
    limits: ToolLimits,
    stream_live: bool,
    args: &Value,
    spill_dir: Option<&Path>,
) -> Result<ToolOutcome> {
    if args.get("background").and_then(Value::as_bool) == Some(true) {
        return Err(anyhow!("Background shell jobs are only available in the main session"));
    }
    let cmd_str = args
        .get("command")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'command'"))?;
    let timeout_secs = bash_timeout_secs(args);

    let mut child = shell_command(cwd, cmd_str).spawn()?;
    let mut group = ShellProcessGroup::new(&child);

    let mut stdout = child.stdout.take().expect("piped stdout");
    let mut stderr = child.stderr.take().expect("piped stderr");
    let mut out_buf = [0; 8192];
    let mut err_buf = [0; 8192];
    let mut pending = [Vec::new(), Vec::new()];
    let mut stdout_open = true;
    let mut stderr_open = true;
    let mut capture = OutputCapture::new(spill_dir, limits.bash_head_bytes, limits.bash_tail_bytes);
    let mut line_count = 0;
    let mut printed = 0;
    let deadline = tokio::time::sleep(Duration::from_secs(timeout_secs));
    let interrupt = tokio::signal::ctrl_c();
    tokio::pin!(deadline, interrupt);

    let status = loop {
        let (stream, chunk) = tokio::select! {
            biased;
            _ = &mut deadline => break Err(format!("Command timed out after {timeout_secs}s.")),
            signal = &mut interrupt => {
                signal?;
                break Err("Command cancelled.".into());
            }
            // Keep the group leader unreaped while a descendant might still own either pipe.
            result = child.wait(), if !stdout_open && !stderr_open => break Ok(result?),
            result = stdout.read(&mut out_buf), if stdout_open => (0, &out_buf[..result?]),
            result = stderr.read(&mut err_buf), if stderr_open => (1, &err_buf[..result?]),
        };
        let bytes = &mut pending[stream];
        if chunk.is_empty() {
            if stream == 0 { stdout_open = false; } else { stderr_open = false; }
        }
        // A pipe read can stop anywhere in a line. Only scan the new
        // bytes, so a long line takes linear time. Bound even a producer
        // that never emits a newline by the full transcript size limit.
        let prior = bytes.len();
        bytes.extend_from_slice(chunk);
        let end = if chunk.is_empty() {
            bytes.len()
        } else if let Some(last) = chunk.iter().rposition(|&b| b == b'\n') {
            prior + last + 1
        } else if bytes.len() >= crate::spill::SESSION_OUTPUT_BYTES {
            crate::persistent_shell::complete_utf8_prefix(bytes)
        } else {
            continue;
        };
        let text = String::from_utf8_lossy(&bytes[..end]);
        if stream_live {
            crate::ui::print_shell_output(theme, &text, &mut printed);
        }
        capture.append(&text);
        line_count += text.bytes().filter(|b| *b == b'\n').count();
        bytes.drain(..end);
    };

    let status = match status {
        Ok(status) => status,
        Err(reason) => {
            drop(group);
            let _ = child.start_kill();
            let _ = child.wait().await;
            // Timeout and interrupt bypass EOF on both pipes.
            for bytes in pending {
                capture.append(&String::from_utf8_lossy(&bytes));
            }
            let output = capture.finish();
            let text = if output.is_empty() {
                reason.clone()
            } else {
                format!("{reason}\n{output}")
            };
            return Ok(ToolOutcome {
                status: ToolStatus::Interrupted,
                output: text,
                ui_summary: reason,
                diff_preview: None,
            });
        }
    };

    group.disarm();
    let code = status.code().unwrap_or(-1);
    let truncated = capture.finish();
    let result_text = if truncated.trim().is_empty() {
        format!("(exit {code}, no output)")
    } else {
        format!("exit {code}\n{truncated}")
    };

    Ok(ToolOutcome {
        status: ToolStatus::completed(code == 0),
        output: result_text,
        ui_summary: format!("exit {code} ({line_count} lines)"),
        diff_preview: None,
    })
}

fn search_files(root: &Path) -> WalkBuilder {
    let mut walk = WalkBuilder::new(root);
    walk.hidden(false).filter_entry(|entry| {
        !entry.path().components().any(|part| part.as_os_str() == ".git")
    });
    walk
}

fn read_grep_text(path: &Path) -> Option<String> {
    let file = fs::File::open(path).ok()?;
    if file.metadata().ok()?.len() > MAX_GREP_FILE_BYTES as u64 {
        return None;
    }
    let mut reader = file.take(MAX_GREP_FILE_BYTES as u64 + 1);
    let mut content = Vec::new();
    reader
        .by_ref()
        .take(GREP_BINARY_PREFIX_BYTES as u64)
        .read_to_end(&mut content)
        .ok()?;
    if content.contains(&0) {
        return None;
    }
    reader.read_to_end(&mut content).ok()?;
    if content.len() > MAX_GREP_FILE_BYTES {
        return None;
    }
    String::from_utf8(content).ok()
}

#[cfg(test)]
fn tool_grep(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    limits: ToolLimits,
    args: &Value,
) -> Result<ToolOutcome> {
    tool_grep_with_spill(cwd, extra_dirs, limits, args, None)
}

fn tool_grep_with_spill(
    cwd: &Path,
    extra_dirs: &[PathBuf],
    limits: ToolLimits,
    args: &Value,
    spill_dir: Option<&Path>,
) -> Result<ToolOutcome> {
    let pattern = args
        .get("pattern")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'pattern'"))?;
    let explicit_sub = args.get("path").and_then(Value::as_str);
    let sub = explicit_sub.unwrap_or(".");
    let file_glob = args
        .get("glob")
        .and_then(Value::as_str)
        .map(|g| Glob::new(g).map(|compiled| compiled.compile_matcher()))
        .transpose()?;

    let re = Regex::new(pattern)?;
    let search_roots: Vec<PathBuf> = match explicit_sub {
        None | Some(".") | Some("") => {
            let mut roots = vec![cwd.to_path_buf()];
            roots.extend(extra_dirs.iter().cloned());
            roots
        }
        Some(p) => vec![resolve_path_in_dirs(cwd, extra_dirs, p)],
    };
    let mut matches: Vec<String> = Vec::new();
    let mut truncated = false;
    let mut total = 0;
    let mut spill = None::<SpillWriter>;
    let mut spill_error = None;

    for root in &search_roots {
        for entry in search_files(root).build().flatten() {
            if !entry.file_type().map(|ft| ft.is_file()).unwrap_or(false) {
                continue;
            }
            let path = entry.path();
            if spill_dir.is_some_and(|directory| path.starts_with(directory) && path != root) {
                continue;
            }
            if let Some(matcher) = &file_glob {
                let name = path.file_name().unwrap_or_default();
                if !matcher.is_match(name) && !matcher.is_match(path) {
                    continue;
                }
            }
            let Some(content) = read_grep_text(path) else {
                continue;
            };
            let display_rel = display_path_for_workspace(cwd, extra_dirs, path);
            for (idx, line) in content.lines().enumerate() {
                if re.is_match(line) {
                    total += 1;
                    let prefix = format!("{}:{}: ", display_rel, idx + 1);
                    let clipped = clip_with_ellipsis(line, 240);
                    if let Some(directory) = spill_dir {
                        if spill.is_none() && spill_error.is_none() && (matches.len() >= limits.grep_matches || clipped != line) {
                            match SpillWriter::new(directory).and_then(|mut writer| {
                                for prior in &matches {
                                    writer.append(prior)?;
                                    writer.append("\n")?;
                                }
                                Ok(writer)
                            }) {
                                Ok(writer) => spill = Some(writer),
                                Err(error) => spill_error = Some(error),
                            }
                        }
                        if let Some(writer) = &mut spill {
                            if let Err(error) = writer.append(&prefix)
                                .and_then(|()| writer.append(line))
                                .and_then(|()| writer.append("\n"))
                            {
                                spill = None;
                                spill_error = Some(error);
                            }
                        }
                    }
                    if matches.len() < limits.grep_matches {
                        matches.push(format!("{prefix}{clipped}"));
                    } else {
                        truncated = true;
                        if spill.is_none() {
                            break;
                        }
                    }
                }
            }
            if truncated && spill.is_none() {
                break;
            }
        }
        if truncated && spill.is_none() {
            break;
        }
    }

    let count = if spill.is_some() { total } else { matches.len() };
    let mut output = if matches.is_empty() {
        format!("No matches for /{pattern}/ in {sub}.")
    } else {
        matches.join("\n")
    };
    if truncated {
        output.push_str(&format!(
            "\n... [capped at {} matches; narrow path or glob]",
            limits.grep_matches
        ));
    }

    if let Some(writer) = spill {
        match writer.finish() {
            Ok(summary) => {
                output.push_str("\n\n");
                output.push_str(&summary);
            }
            Err(error) => spill_error = Some(error),
        }
    }
    if let Some(error) = spill_error {
        output.push_str(&format!("\nCould not save full output: {error:#}"));
    }

    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output,
        ui_summary: format!("{count} match(es)"),
        diff_preview: None,
    })
}

fn tool_glob(cwd: &Path, extra_dirs: &[PathBuf], args: &Value) -> Result<ToolOutcome> {
    let pattern = args
        .get("pattern")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'pattern'"))?;
    let explicit_sub = args.get("path").and_then(Value::as_str);
    let matcher = Glob::new(pattern)?.compile_matcher();
    let search_roots: Vec<PathBuf> = match explicit_sub {
        None | Some(".") | Some("") => {
            let mut roots = vec![cwd.to_path_buf()];
            roots.extend(extra_dirs.iter().cloned());
            roots
        }
        Some(p) => vec![resolve_path_in_dirs(cwd, extra_dirs, p)],
    };

    let mut found = Vec::new();
    for root in &search_roots {
        for entry in search_files(root).build().flatten() {
            if !entry.file_type().map(|ft| ft.is_file()).unwrap_or(false) {
                continue;
            }
            let path = entry.path();
            let rel = path.strip_prefix(root).unwrap_or(path);
            if matcher.is_match(rel) || matcher.is_match(path.file_name().unwrap_or_default()) {
                found.push(display_path_for_workspace(cwd, extra_dirs, path));
            }
        }
    }
    found.sort();
    found.dedup();

    let total = found.len();
    let truncated = total > MAX_GLOB_RESULTS;
    found.truncate(MAX_GLOB_RESULTS);

    let mut output = if found.is_empty() {
        format!("No files matched '{pattern}'.")
    } else {
        found.join("\n")
    };
    if truncated {
        output.push_str(&format!("\n... [showing {MAX_GLOB_RESULTS} of {total} files]"));
    }

    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output,
        ui_summary: format!("{total} file(s)"),
        diff_preview: None,
    })
}

async fn tool_dojo_panes(dojo: &DojoBus) -> Result<ToolOutcome> {
    let val = dojo.list_panes().await?;
    let count = val
        .get("panes")
        .and_then(Value::as_array)
        .map(|a| a.len())
        .unwrap_or(0);
    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output: serde_json::to_string_pretty(&val)?,
        ui_summary: format!("{count} pane(s)"),
        diff_preview: None,
    })
}

async fn tool_dojo_send(dojo: &DojoBus, args: &Value) -> Result<ToolOutcome> {
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'pane'"))?;
    let text = args.get("text").and_then(Value::as_str);
    let msg_type = args.get("type").and_then(Value::as_str);
    let fields = args.get("fields");
    let val = dojo.send_pane(pane, text, msg_type, fields).await?;
    let delivered = val
        .get("delivered")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output: serde_json::to_string_pretty(&val)?,
        ui_summary: if delivered {
            format!("delivered to {pane}")
        } else {
            format!("queued for {pane}")
        },
        diff_preview: None,
    })
}

async fn tool_dojo_read(dojo: &DojoBus, args: &Value) -> Result<ToolOutcome> {
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'pane'"))?;
    let lines = args.get("lines").and_then(Value::as_u64).unwrap_or(40);
    let val = dojo.read_pane(pane, lines).await?;
    let text = val
        .get("text")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let count = text.lines().count();
    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output: if text.is_empty() {
            serde_json::to_string_pretty(&val)?
        } else {
            text
        },
        ui_summary: format!("{count} lines from {pane}"),
        diff_preview: None,
    })
}

async fn tool_dojo_watch(dojo: &DojoBus, args: &Value) -> Result<ToolOutcome> {
    let pane = args
        .get("pane")
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow!("missing 'pane'"))?;
    let val = dojo.watch_pane(pane).await?;
    Ok(ToolOutcome {
        status: ToolStatus::Success,
        output: serde_json::to_string_pretty(&val)?,
        ui_summary: format!("watching {pane}"),
        diff_preview: None,
    })
}

/// Truncates `s` to at most `max_chars` Unicode scalar values, appending `…` if clipped.
/// Safe on multi-byte UTF-8 boundaries.
fn clip_with_ellipsis(s: &str, max_chars: usize) -> String {
    let mut chars = s.chars();
    let prefix: String = chars.by_ref().take(max_chars).collect();
    if chars.next().is_some() {
        format!("{prefix}…")
    } else {
        prefix
    }
}

pub fn truncate_head_tail(text: &str, head_bytes: usize, tail_bytes: usize) -> String {
    if text.len() <= head_bytes + tail_bytes {
        return text.to_string();
    }
    let mut head_end = head_bytes.min(text.len());
    while head_end > 0 && !text.is_char_boundary(head_end) {
        head_end -= 1;
    }
    let mut tail_start = text.len().saturating_sub(tail_bytes);
    while tail_start < text.len() && !text.is_char_boundary(tail_start) {
        tail_start += 1;
    }
    let omitted = tail_start.saturating_sub(head_end);
    format!(
        "{}\n... [truncated {omitted} bytes of middle output to protect local KV cache] ...\n{}",
        &text[..head_end],
        &text[tail_start..]
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[cfg(unix)]
    #[tokio::test]
    async fn bash_timeout_keeps_output_and_stops_children() {
        let dir = tempdir().unwrap();
        let result = tool_bash(
            dir.path(),
            Theme::new(false),
            ToolLimits::default(),
            false,
            &json!({
                "command": "printf 'before timeout'; (sleep 2; touch child-finished) & wait",
                "timeout_secs": 1,
            }),
            None,
        )
        .await
        .unwrap();

        tokio::time::sleep(Duration::from_millis(1200)).await;
        assert!(!dir.path().join("child-finished").exists());
        assert_eq!(result.status, ToolStatus::Interrupted);
        assert!(result.output.contains("timed out"));
        assert!(result.output.contains("before timeout"));
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn bash_keeps_lines_across_pipe_reads() {
        let dir = tempdir().unwrap();
        let result = tool_bash(
            dir.path(), Theme::new(false), ToolLimits::default(), false,
            &json!({"command": "printf abc; sleep .1; echo diagnostic >&2; sleep .1; echo def; printf tail"}),
            None,
        ).await.unwrap();
        assert!(result.output.contains("abcdef\n"), "{}", result.output);
        assert!(result.output.contains("\ndiagnostic\n"));
        assert!(result.output.ends_with("tail"));
    }

    #[cfg(target_os = "linux")]
    #[tokio::test]
    async fn bash_stdin_is_dev_null() {
        let dir = tempdir().unwrap();
        let result = tool_bash(
            dir.path(),
            Theme::new(false),
            ToolLimits::default(),
            false,
            &json!({"command": "test /proc/self/fd/0 -ef /dev/null"}),
            None,
        )
        .await
        .unwrap();
        assert!(result.status.ok(), "{}", result.output);
    }

    #[test]
    fn partial_read_never_recommends_the_current_offset() {
        let dir = tempdir().unwrap();
        let limits = ToolLimits { read_bytes: 192, ..ToolLimits::default() };
        for offset in [1, 2] {
            let leading = if offset == 1 { "" } else { "short\n" };
            fs::write(dir.path().join("f"), format!("{leading}{}\nnext\n", "界".repeat(300))).unwrap();
            let read = |offset| tool_read(dir.path(), &[], limits, &json!({"path":"f","offset":offset})).unwrap();
            let result = read(offset);
            assert!(result.output.contains("partial"), "{}", result.output);
            assert!(!result.output.contains("byte ranges"));
            assert!(result.output.contains("界"));
            assert!(result.output.len() <= limits.read_bytes);
            assert!(!result.output.contains(&format!("offset={offset} ")));
            assert!(result.output.contains(&format!("offset={}", offset+1)));
            assert!(read(offset+1).output.contains("next"));
            if offset == 2 { assert!(read(1).output.contains("offset=2")); }
        }
        fs::write(dir.path().join("f"), "a".repeat(500)).unwrap();
        let result = tool_read(dir.path(), &[], limits, &json!({"path":"f"})).unwrap();
        assert!(result.output.contains("partial") && result.output.contains("bytes"));
        assert!(!result.output.contains("offset="));
    }

    #[test]
    fn grep_spills_full_lines_and_matches_beyond_the_preview() {
        let temp = tempdir().unwrap();
        let file = temp.path().join("input.txt");
        let tail = "a".repeat(300);
        fs::write(&file, format!("match first\nmatch {tail}\nmatch last\n")).unwrap();
        let spill_dir = temp.path().join("spill");
        let limits = ToolLimits { grep_matches: 1, ..ToolLimits::default() };
        let outcome = tool_grep_with_spill(
            temp.path(), &[], limits, &json!({"pattern": "match"}), Some(&spill_dir)
        ).unwrap();
        assert!(outcome.output.contains("match first"));
        assert!(!outcome.output.contains("match last"));
        assert!(outcome.output.contains("3 lines"));
        let saved = fs::read_dir(&spill_dir).unwrap().next().unwrap().unwrap().path();
        let text = fs::read_to_string(saved).unwrap();
        assert!(text.contains(&tail));
        assert!(text.contains("match last"));
    }

    #[test]
    fn search_skips_git_metadata_and_grep_skips_binary_and_large_files() {
        let dir = tempdir().unwrap();
        let root = dir.path();
        fs::create_dir(root.join(".git")).unwrap();
        fs::write(root.join(".git/config"), "needle in git\n").unwrap();
        fs::write(root.join(".readable"), "needle in a dotfile\n").unwrap();
        fs::write(root.join("binary.dat"), b"needle\0binary").unwrap();
        fs::write(root.join("large.txt"), format!("needle {}", "a".repeat(2 * 1024 * 1024))).unwrap();

        let result = tool_grep(root, &[], ToolLimits::default(), &json!({"pattern": "needle"})).unwrap();
        assert!(result.output.contains(".readable"));
        assert!(!result.output.contains(".git/config"));
        assert!(!result.output.contains("binary.dat"));
        assert!(!result.output.contains("large.txt"));

        let glob = tool_glob(root, &[], &json!({"pattern": "**/*"})).unwrap();
        assert!(glob.output.contains(".readable"));
        assert!(!glob.output.contains(".git/config"));
        let explicit = tool_glob(root, &[], &json!({"path": ".git", "pattern": "**/*"})).unwrap();
        assert!(!explicit.output.contains(".git/config"));
    }

    #[test]
    fn unchanged_edit_never_opens_the_file_for_writing() {
        let dir = tempdir().unwrap();
        let path = dir.path().join("f");
        fs::write(&path, "a\r\nuntouched\r\n").unwrap();
        let old = std::time::UNIX_EPOCH + std::time::Duration::from_secs(123456);
        fs::File::options().write(true).open(&path).unwrap().set_modified(old).unwrap();
        let theme = Theme::new(false);
        for args in [
            json!({"path":"f", "old_string":"a", "new_string":"a"}),
            json!({"path":"f", "edits":[{"old_string":"a","new_string":"b"},
                                       {"old_string":"b","new_string":"a"}]}),
        ] {
            let result = tool_edit(dir.path(), &[], theme, &args).unwrap();
            assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), old);
            assert_eq!(result.status, ToolStatus::Unchanged);
            assert!(result.output.contains("unchanged"));
            assert!(result.diff_preview.is_none());
            assert!(preview_mutating_diff(dir.path(), theme, "edit", &args).is_none());
        }
        let args = json!({"path":"f", "edits":[{"old_string":"a","new_string":"b"},
                                                {"old_string":"b","new_string":"c"}]});
        assert_eq!(tool_edit(dir.path(), &[], theme, &args).unwrap().status, ToolStatus::Changed);
        assert_eq!(fs::read(&path).unwrap(), b"c\r\nuntouched\r\n");
    }

    #[test]
    fn exact_edit_replaces_only_the_validated_indentation_matches() {
        let deeper = "        foo();\n";
        let target = "    foo();\n";
        let replacement = "    bar();\n";
        for (input, replace_all, expected, count) in [
            (format!("{deeper}{target}"), false, format!("{deeper}{replacement}"), 1),
            (format!("{deeper}{target}{deeper}{target}"), true,
             format!("{deeper}{replacement}{deeper}{replacement}"), 2),
        ] {
            let args = json!({
                "old_string": "    foo();",
                "new_string": "    bar();",
                "replace_all": replace_all,
            });
            assert_eq!(apply_single_edit(&input, "a.rs", &args).unwrap(), (expected, count, false));
        }
    }

    #[test]
    fn whitespace_normalized_edit_preserves_crlf_and_untouched_lines() {
        let input = "before\r\n    foo();\r\n    after();\r\n";
        let args = json!({
            "old_string": "  foo();",
            "new_string": "    bar();\n    baz();",
        });
        let expected = "before\r\n    bar();\r\n    baz();\r\n    after();\r\n";
        assert_eq!(apply_single_edit(input, "a.rs", &args).unwrap(), (expected.into(), 1, true));
    }

    #[test]
    fn foreground_wait_is_bounded() {
        assert_eq!(bash_timeout_secs(&json!({})), 60);
        assert_eq!(bash_timeout_secs(&json!({"timeout_secs": 0})), 1);
        assert_eq!(bash_timeout_secs(&json!({"timeout_secs": 390})), 390);
        assert_eq!(bash_timeout_secs(&json!({"timeout_secs": 9999})), 3600);
    }

    #[test]
    fn web_fetch_uses_external_tool_permissions() {
        let args = json!({ "url": "https://example.com" });
        let approvals = HashSet::new();
        let permission = |mode| evaluate_permission(mode, &approvals, &approvals, WEB_FETCH, &args, false);
        assert!(matches!(permission(PermissionMode::Plan), PermissionDecision::Deny(_)));
        assert!(matches!(permission(PermissionMode::Manual), PermissionDecision::Ask));
        assert!(matches!(permission(PermissionMode::AcceptEdits), PermissionDecision::Ask));
        assert!(matches!(permission(PermissionMode::Auto), PermissionDecision::Allow));
    }

    #[test]
    fn bash_scope_descriptions_match_existing_word_boundaries() {
        let scope = bash_scope_key("git -C . status").unwrap();
        assert_eq!(scope, "bash(git*)");
        assert_eq!(bash_scope_key("git -C . log").as_deref(), Some(scope.as_str()));
        assert_ne!(bash_scope_key("git status").as_deref(), Some(scope.as_str()));
        assert!(describe_bash_scope(&scope).unwrap().contains("second word absent or starting with '-'"));

        let scope = bash_scope_key("cargo test --release").unwrap();
        let label = describe_bash_scope(&scope).unwrap();
        assert!(label.contains("second word exactly \"test\""));
        assert!(label.contains("any later arguments"));

        let scope = bash_scope_key("rm scratch.log").unwrap();
        assert!(describe_bash_scope(&scope).unwrap().contains("first word exactly \"rm\", any arguments"));
        assert!(describe_bash_scope("mcp__test__*").is_none());
    }

    #[test]
    fn approval_keeps_long_commands_and_escapes_terminal_controls() {
        let long = format!("echo {} tail", "a".repeat(200));
        assert_eq!(approval_detail("bash", &json!({"command": long}), "short"), long);
        let unsafe_text = "echo first\r\u{1b}[2Kecho last";
        let shown = approval_detail("bash", &json!({"command": unsafe_text}), "short");
        assert_eq!(shown, r"echo first\u{d}\u{1b}[2Kecho last");
        assert_eq!(bash_scope_key("echo first\n"), None);
    }

    #[test]
    fn scoped_bash_permissions_and_closure_guard() {
        let allowed_tools = HashSet::new();
        let allowed_scopes = HashSet::from(["bash(cargo test*)".to_string()]);

        assert_eq!(
            bash_scope_key("cargo test --release"),
            Some("bash(cargo test*)".into())
        );
        assert_eq!(bash_scope_key("cargo test && rm -rf /"), None);

        assert_eq!(
            evaluate_permission(
                PermissionMode::Manual,
                &allowed_tools,
                &allowed_scopes,
                "bash",
                &json!({"command": "cargo test --nocapture"}),
                false
            ),
            PermissionDecision::Allow
        );
        assert_eq!(
            evaluate_permission(
                PermissionMode::Auto,
                &allowed_tools,
                &allowed_scopes,
                "bash",
                &json!({"command": "cargo test"}),
                true
            ),
            PermissionDecision::Ask
        );
    }

    #[tokio::test]
    async fn outline_batch_edit_and_mismatch_window_work() {
        let dir = tempdir().unwrap();
        let theme = Theme::new(false);
        let dojo = DojoBus::new(None, 7788);
        let limits = ToolLimits::for_context(16_384);

        fs::write(
            dir.path().join("lib.rs"),
            "pub struct Foo {\n    pub a: i32,\n}\n\npub fn alpha() -> i32 {\n    1\n}\n\npub fn beta() -> i32 {\n    2\n}\n",
        )
        .unwrap();

        let outline = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "outline",
            r#"{"path":"lib.rs"}"#,
        )
        .await;
        assert!(outline.status.ok());
        assert!(outline.output.contains("1 | pub struct Foo"));
        assert!(outline.output.contains("5 | pub fn alpha()"));
        assert!(outline.output.contains("9 | pub fn beta()"));

        // Batch edit both functions atomically in one call.
        let batch = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "edit",
            r#"{"path":"lib.rs","edits":[{"old_string":"    1","new_string":"    10","start_line":5,"end_line":7},{"old_string":"    2","new_string":"    20","start_line":9,"end_line":11}]}"#,
        )
        .await;
        assert!(batch.status.ok());
        let updated = fs::read_to_string(dir.path().join("lib.rs")).unwrap();
        assert!(updated.contains("    10") && updated.contains("    20"));

        // Mismatch includes a numbered window around the closest symbol!
        let miss = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "edit",
            r#"{"path":"lib.rs","old_string":"pub fn alpha() -> u64 {\n    999\n}","new_string":"pub fn alpha() -> i32 {\n    42\n}"}"#,
        )
        .await;
        assert!(!miss.status.ok());
        assert!(miss.output.contains("Closest lines in file"));
        assert!(miss.output.contains("5 | pub fn alpha()"));
    }

    #[tokio::test]
    async fn forgiving_edit_and_pre_approval_diff_preview() {
        let dir = tempdir().unwrap();
        let theme = Theme::new(false);
        let dojo = DojoBus::new(None, 7788);
        let limits = ToolLimits::default();
        fs::write(dir.path().join("a.rs"), "fn main() {\n    let x = 1;\n}\n").unwrap();

        let args = json!({
            "path": "a.rs",
            "old_string": "  let x = 1;",
            "new_string": "    let x = 42;"
        });
        let preview = preview_mutating_diff(dir.path(), theme, "edit", &args).unwrap();
        assert!(preview.contains("-    let x = 1;"));
        assert!(preview.contains("+    let x = 42;"));
        assert!(fs::read_to_string(dir.path().join("a.rs")).unwrap().contains("let x = 1;"));

        let res = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "edit",
            &args.to_string(),
        )
        .await;
        assert!(res.status.ok());
        assert!(fs::read_to_string(dir.path().join("a.rs")).unwrap().contains("let x = 42;"));
    }

    #[tokio::test]
    async fn multibyte_slices_do_not_panic_in_bash_outline_or_grep() {
        // Probe P4: bash summary with 2-byte 'å' straddling byte 80 (starts at byte 79).
        let cmd = format!("{}å{}", "a".repeat(79), "b".repeat(20));
        let bash_summary = summarize_tool_args("bash", &json!({ "command": cmd }));
        assert!(bash_summary.ends_with('…'));
        assert!(bash_summary.contains('å'));

        let dir = tempdir().unwrap();
        let theme = Theme::new(false);
        let dojo = DojoBus::new(None, 7788);
        let limits = ToolLimits::for_context(16_384);

        // Probe P2: outline symbol line with 2-byte 'ä' straddling byte 140 (starts at byte 139).
        let outline_line = format!("pub fn {}ä{}() {{}}\n", "x".repeat(132), "y".repeat(30));
        assert_eq!(outline_line.as_bytes()[139], "ä".as_bytes()[0]);
        fs::write(dir.path().join("sym.rs"), &outline_line).unwrap();
        let outline = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "outline",
            r#"{"path":"sym.rs"}"#,
        )
        .await;
        assert!(outline.status.ok());
        assert!(outline.output.contains('ä'));
        assert!(outline.output.contains('…'));

        // Probe P3: grep match line with 2-byte 'ö' straddling byte 240 (starts at byte 239).
        let grep_line = format!("needle_{}ö{}\n", "z".repeat(232), "w".repeat(30));
        assert_eq!(grep_line.as_bytes()[239], "ö".as_bytes()[0]);
        fs::write(dir.path().join("note.txt"), &grep_line).unwrap();
        let grep = execute_tool(
            dir.path(),
            theme,
            &dojo,
            limits,
            false,
            "grep",
            r#"{"pattern":"needle_"}"#,
        )
        .await;
        assert!(grep.status.ok());
        assert!(grep.output.contains('ö'));
        assert!(grep.output.contains('…'));
    }

    #[tokio::test]
    async fn extra_dir_colliding_basename_emits_unambiguous_path_and_roundtrips() {
        let primary = tempdir().unwrap();
        let extra_parent = tempdir().unwrap();
        let extra_dir = extra_parent.path().join("shared_pkg");
        fs::create_dir_all(&extra_dir).unwrap();
        fs::create_dir_all(primary.path().join("shared_pkg")).unwrap();

        fs::write(
            primary.path().join("shared_pkg/item.rs"),
            "pub const MARKER: &str = \"PRIMARY_VALUE\";\n",
        )
        .unwrap();
        let extra_file = extra_dir.join("item.rs");
        fs::write(
            &extra_file,
            "pub const MARKER: &str = \"EXTRA_VALUE\";\n",
        )
        .unwrap();

        let extra_dirs = vec![extra_dir.clone()];
        let theme = Theme::new(false);
        let dojo = DojoBus::new(None, 7788);
        let limits = ToolLimits::for_context(16_384);

        let glob_res = execute_tool_with_dirs(
            primary.path(),
            &extra_dirs,
            theme,
            &dojo,
            limits,
            false,
            "glob",
            r#"{"pattern":"**/*.rs"}"#,
        )
        .await;
        assert!(glob_res.status.ok());
        let emitted_paths: Vec<&str> = glob_res.output.lines().collect();
        assert!(emitted_paths.contains(&"shared_pkg/item.rs"));
        let extra_emitted = emitted_paths
            .iter()
            .copied()
            .find(|p| *p != "shared_pkg/item.rs")
            .expect("expected colliding extra-dir path to be emitted separately");
        assert_eq!(extra_emitted, extra_file.display().to_string());

        let grep_res = execute_tool_with_dirs(
            primary.path(),
            &extra_dirs,
            theme,
            &dojo,
            limits,
            false,
            "grep",
            r#"{"pattern":"EXTRA_VALUE"}"#,
        )
        .await;
        assert!(grep_res.status.ok());
        let grep_path = grep_res
            .output
            .lines()
            .next()
            .unwrap()
            .split(':')
            .next()
            .unwrap();
        assert_eq!(grep_path, extra_file.display().to_string());

        let read_res = execute_tool_with_dirs(
            primary.path(),
            &extra_dirs,
            theme,
            &dojo,
            limits,
            false,
            "read",
            &json!({ "path": grep_path }).to_string(),
        )
        .await;
        assert!(read_res.status.ok());
        assert!(read_res.output.contains("EXTRA_VALUE"));
        assert!(!read_res.output.contains("PRIMARY_VALUE"));

        let edit_res = execute_tool_with_dirs(
            primary.path(),
            &extra_dirs,
            theme,
            &dojo,
            limits,
            false,
            "edit",
            &json!({
                "path": grep_path,
                "old_string": "EXTRA_VALUE",
                "new_string": "EXTRA_UPDATED"
            })
            .to_string(),
        )
        .await;
        assert!(edit_res.status.ok());
        assert!(
            fs::read_to_string(&extra_file)
                .unwrap()
                .contains("EXTRA_UPDATED")
        );
        assert!(
            fs::read_to_string(primary.path().join("shared_pkg/item.rs"))
                .unwrap()
                .contains("PRIMARY_VALUE")
        );
    }

    #[test]
    fn filter_tools_with_flags_enforces_no_tools_and_no_builtin_tools() {
        let mut defs = tool_definitions(true, true, true);
        defs.push(ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: "mcp__demo__ping".into(),
                description: "Demo MCP tool".into(),
                parameters: json!({ "type": "object", "properties": {} }),
            },
        });

        let none = filter_tools_with_flags(defs.clone(), true, false, None, None);
        assert!(none.is_empty(), "--no-tools must strip every tool");

        let mcp_only = filter_tools_with_flags(defs.clone(), false, true, None, None);
        let names: Vec<&str> = mcp_only.iter().map(|t| t.function.name.as_str()).collect();
        assert_eq!(names, vec!["mcp_search", "mcp__demo__ping"]);

        // Combining --no-builtin-tools with --exclude-tools filters remaining MCP tools.
        let filtered_mcp =
            filter_tools_with_flags(defs, false, true, None, Some("mcp_search"));
        let names2: Vec<&str> = filtered_mcp
            .iter()
            .map(|t| t.function.name.as_str())
            .collect();
        assert_eq!(names2, vec!["mcp__demo__ping"]);
    }
}
