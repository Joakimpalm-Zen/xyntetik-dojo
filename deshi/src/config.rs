use clap::{Parser, ValueEnum};
use std::path::PathBuf;

/// Deshi, a Dojo-native Rust coding agent for local models via Xyntetik Runner and vLLM.
#[derive(Parser, Debug, Clone)]
#[command(name = "deshi", version, about)]
pub struct Cli {
    /// Initial prompt (runs non-interactively with -p/--print, or seeds the interactive session).
    pub prompt: Vec<String>,

    /// Non-interactive print mode: process the prompt, print the session summary, and exit.
    #[arg(short = 'p', long = "print")]
    pub print_mode: bool,

    /// Output mode: text (default), json / stream-json (NDJSON event stream), or rpc (bidirectional NDJSON stdin/stdout automation).
    #[arg(long = "mode", alias = "output-format", value_enum, default_value_t = OutputMode::Text)]
    pub mode: OutputMode,

    /// Input format: text (default) or stream-json (NDJSON commands over stdin for headless automation).
    #[arg(long = "input-format", value_enum, default_value_t = InputFormat::Text)]
    pub input_format: InputFormat,

    /// Enforce structured JSON output matching an inline JSON Schema object or a path to a .json schema file.
    #[arg(long = "json-schema")]
    pub json_schema: Option<String>,

    /// Overall timeout in seconds for headless (-p/--print or --input-format stream-json) execution.
    #[arg(long = "print-timeout")]
    pub print_timeout: Option<u64>,

    /// Base URL for the local Xyntetik Runner or vLLM server (default http://127.0.0.1:8080/v1).
    #[arg(long = "url", env = "DOJO_RUNNER_URL", default_value = "http://127.0.0.1:8080/v1")]
    pub base_url: String,

    /// Optional Bearer API key (defaults to "runner" for local servers).
    #[arg(long = "api-key", env = "DESHI_API_KEY", default_value = "runner")]
    pub api_key: String,

    /// Export the active branch of a Deshi session to HTML without contacting a model.
    #[arg(long, value_names = ["SESSION", "OUTPUT"], num_args = 1..=2, conflicts_with_all = ["prompt", "list_models"])]
    pub export: Vec<PathBuf>,

    /// Print served model IDs, optionally filtered by a fuzzy search, and exit.
    #[arg(long, value_name = "SEARCH", num_args = 0..=1, default_missing_value = "", conflicts_with = "prompt")]
    pub list_models: Option<String>,

    /// Model ID to use (auto-discovered from GET /v1/models when omitted).
    #[arg(short = 'm', long = "model")]
    pub model: Option<String>,

    /// Choose a tool profile. Auto detects Inkling 2 Mini by served filename.
    #[arg(long, value_parser = ["auto", "inkling-2-mini", "default"])]
    pub profile: Option<String>,

    /// Authorize automatic tools and refuse any remaining interactive decisions.
    #[arg(long)]
    pub unattended: bool,

    /// Start with a named agent profile (e.g. reviewer, tester, researcher, or a custom profile in .dojo/agents/).
    #[arg(long = "agent")]
    pub agent_profile: Option<String>,

    /// Working directory for file and shell tools (defaults to current directory).
    #[arg(short = 'C', long = "cwd")]
    pub cwd: Option<PathBuf>,

    /// Append text to the static frozen system prompt (used by Dojo for peer rules).
    #[arg(long = "append-system-prompt")]
    pub append_system_prompt: Option<String>,

    /// Disable automatic loading of AGENTS.md / CLAUDE.md from the workspace.
    #[arg(long = "no-context-files")]
    pub no_context_files: bool,

    /// Additional workspace directories accessible to tools, `@file` mentions, and `AGENTS.md` loading (repeatable).
    #[arg(long = "add-dir")]
    pub add_dirs: Vec<PathBuf>,

    /// Comma-separated allowlist of tools to enable (e.g. "read,grep,glob" for read-only).
    #[arg(short = 't', long = "tools")]
    pub tools: Option<String>,

    /// Comma-separated denylist of tools to exclude (e.g. "bash,write").
    #[arg(long = "exclude-tools")]
    pub exclude_tools: Option<String>,

    /// Disable all tools (built-in coding, Dojo, task, subagent, and MCP tools) for pure-text automation.
    #[arg(long = "no-tools")]
    pub no_tools: bool,

    /// Disable all built-in tools (coding, Dojo, task, subagent) while keeping configured MCP tools enabled.
    #[arg(long = "no-builtin-tools")]
    pub no_builtin_tools: bool,

    /// Load an MCP servers JSON config file (repeatable; auto-loads ~/.dojo/mcp.json and .dojo/mcp.json).
    #[arg(long = "mcp-config")]
    pub mcp_configs: Vec<PathBuf>,

    /// Disable MCP server discovery and connection.
    #[arg(long = "no-mcp")]
    pub no_mcp: bool,

    /// Load a skill file or directory (repeatable; auto-loads ~/.dojo/skills, .dojo/skills, .claude/skills).
    #[arg(long = "skill")]
    pub skills: Vec<PathBuf>,

    /// Disable skills discovery and loading.
    #[arg(long = "no-skills")]
    pub no_skills: bool,

    /// Load a prompt template file or directory (repeatable; auto-loads ~/.dojo/prompts and .dojo/prompts).
    #[arg(long = "prompt-template")]
    pub prompt_templates: Vec<PathBuf>,

    /// Disable prompt templates discovery and loading.
    #[arg(long = "no-prompt-templates")]
    pub no_prompt_templates: bool,

    /// Pin the static system prompt + tools via Runner's POST /v1/runner/contexts when supported.
    #[arg(long = "pin-context", default_value_t = true)]
    pub pin_context: bool,

    /// Disable Runner context_id pinning.
    #[arg(long = "no-pin-context")]
    pub no_pin_context: bool,

    /// Optional hooks JSON config file (in addition to ~/.dojo/deshi.json and .dojo/deshi.json).
    #[arg(long = "hooks-config")]
    pub hooks_config: Option<PathBuf>,

    /// Permission mode governing mutating tools (edit, write, bash) and external MCP tools.
    #[arg(long = "permission-mode", value_enum)]
    pub permission_mode: Option<PermissionMode>,

    /// Bypass all interactive permission prompts (equivalent to --permission-mode auto).
    #[arg(long = "dangerously-skip-permissions")]
    pub skip_permissions: bool,

    /// Trust project-local settings and hooks for this run.
    #[arg(long = "approve", alias = "trust-project")]
    pub approve: bool,

    /// Refuse project-local settings and hooks for this run (overrides saved /trust).
    #[arg(long = "no-approve")]
    pub no_approve: bool,

    /// Opt in to language-server tools for trusted projects (default off).
    #[arg(long = "lsp")]
    pub lsp: bool,


    /// How to render the model's encapsulated thinking/reasoning channel.
    #[arg(long = "thinking-display", value_enum)]
    pub thinking_display: Option<ThinkingDisplay>,

    /// Initial reasoning/thinking level (off, minimal, low, medium, high, xhigh, max).
    #[arg(long = "thinking", value_enum)]
    pub thinking: Option<ThinkingLevel>,

    /// Optional Runner reasoning_budget (max thinking tokens before forced close).
    #[arg(long = "reasoning-budget")]
    pub reasoning_budget: Option<u32>,

    /// Optional reasoning effort hint (low, medium, high, xhigh).
    #[arg(long = "reasoning-effort")]
    pub reasoning_effort: Option<String>,

    /// Enable Runner's server-side loop_guard on reasoning turns.
    #[arg(long = "loop-guard", default_value_t = true)]
    pub loop_guard: bool,

    /// Disable Runner's server-side loop_guard.
    #[arg(long = "no-loop-guard")]
    pub no_loop_guard: bool,

    /// Maximum retry attempts for transient connection errors and HTTP 5xx (default: 3).
    #[arg(long = "max-retries")]
    pub max_retries: Option<u32>,

    /// Initial exponential backoff delay in milliseconds before retrying (default: 2000).
    #[arg(long = "retry-base-delay-ms")]
    pub retry_base_delay_ms: Option<u64>,

    /// Idle timeout in milliseconds while awaiting SSE headers/chunks (0 disables; default: 300000).
    #[arg(long = "http-idle-timeout-ms")]
    pub http_idle_timeout_ms: Option<u64>,

    /// Override context window size (auto-detected from Runner/vLLM when omitted).
    #[arg(long = "context-window")]
    pub context_window: Option<u32>,

    /// Soft working context ceiling before batch pruning triggers (default: 85% of context).
    #[arg(long = "soft-context")]
    pub soft_context: Option<u32>,

    /// Override max completion tokens per turn.
    #[arg(long = "max-tokens", value_parser = clap::value_parser!(u32).range(1..))]
    pub max_tokens: Option<u32>,

    /// Sampling temperature (omit to let Runner use the model's publisher preset).
    #[arg(long = "temperature")]
    pub temperature: Option<f32>,

    /// Maximum tool-calling rounds per user prompt.
    #[arg(long = "max-steps")]
    pub max_steps: Option<usize>,

    /// Continue the most recent session for this working directory.
    #[arg(short = 'c', long = "continue")]
    pub continue_session: bool,

    /// Resume a specific session by full or partial ID (or display name).
    #[arg(short = 'r', long = "resume")]
    pub resume: Option<String>,

    /// Open a session by file path or full/partial ID.
    #[arg(long = "session")]
    pub session: Option<String>,

    /// Fork an existing session (by file path or full/partial ID) into a new session.
    #[arg(long = "fork")]
    pub fork: Option<String>,

    /// Create or resume a session with this exact ID (matches Dojo's session-restore flow).
    #[arg(long = "session-id")]
    pub session_id: Option<String>,

    /// Directory for session storage and lookup (overrides default ~/.dojo/deshi-sessions/<slug>).
    #[arg(long = "session-dir", env = "DESHI_SESSION_DIR")]
    pub session_dir: Option<PathBuf>,

    /// With `deshi changes`: print one JSON object.
    #[arg(long = "json")]
    pub json: bool,

    /// With `deshi changes --json`: include each change's unified diff.
    #[arg(long = "diff")]
    pub diff: bool,

    /// Directory for persistent per-project memory (overrides default ~/.dojo/deshi-memory/<slug>).
    #[arg(long = "memory-dir", env = "DESHI_MEMORY_DIR")]
    pub memory_dir: Option<PathBuf>,

    /// Disable persistent cross-session memory loading and the `memory` tool.
    #[arg(long = "no-memory")]
    pub no_memory: bool,

    /// Set the session display name.
    #[arg(short = 'n', long = "name")]
    pub name: Option<String>,

    /// Do not save this session to disk.
    #[arg(long = "no-session")]
    pub no_session: bool,

    /// Run a JSON eval suite against the configured Runner/vLLM server and print benchmark stats.
    #[arg(long = "eval")]
    pub eval_suite: Option<PathBuf>,

    /// Optional output path for the JSON eval report (used with --eval).
    #[arg(long = "eval-out")]
    pub eval_out: Option<PathBuf>,

    /// Disable ANSI colors.
    #[arg(long = "no-color", env = "NO_COLOR", num_args = 0..=1, require_equals = true, default_missing_value = "1")]
    pub no_color: Option<String>,

    /// Xyntetik Dojo pane name (set automatically inside Dojo panes, e.g. `worker2`).
    #[arg(long = "dojo-pane", env = "DOJO_PANE", hide = true)]
    pub dojo_pane: Option<String>,

    /// Xyntetik Dojo bus auth token (set automatically inside Dojo panes).
    #[arg(long = "dojo-token", env = "DOJO_TOKEN", hide = true)]
    pub dojo_token: Option<String>,

    /// Xyntetik Dojo loopback bus port.
    #[arg(long = "dojo-port", env = "DOJO_PORT", default_value_t = 7788, hide = true)]
    pub dojo_port: u16,
}

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum OutputMode {
    Text,
    #[value(alias = "stream-json")]
    Json,
    /// Bidirectional NDJSON stdin/stdout automation (shorthand for `--mode json --input-format stream-json` with command response acks).
    Rpc,
}

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum InputFormat {
    Text,
    #[value(name = "stream-json")]
    StreamJson,
}

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum PermissionMode {
    /// Read-only: blocks edit, write, and bash.
    Plan,
    /// Prompts before edit, write, bash, and MCP tools.
    Manual,
    /// Auto-approves edit and write; prompts before bash and MCP tools.
    AcceptEdits,
    /// Reviews routine project file edits with the configured helper model.
    AutoReview,
    /// Auto-approves all normal tool calls (still guards Runner-synthesized closures).
    Auto,
}

impl PermissionMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Plan => "plan",
            Self::Manual => "manual",
            Self::AcceptEdits => "accept-edits",
            Self::AutoReview => "auto-review",
            Self::Auto => "auto",
        }
    }

    pub fn parse_str(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "plan" => Some(Self::Plan),
            "manual" => Some(Self::Manual),
            "accept-edits" | "acceptedits" => Some(Self::AcceptEdits),
            "auto-review" => Some(Self::AutoReview),
            "auto" => Some(Self::Auto),
            _ => None,
        }
    }
}

#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThinkingDisplay {
    /// Show a single live-updating status line that collapses to a summary once output begins.
    Collapsed,
    /// Stream thinking text inside a dimmed bordered block.
    Expanded,
    /// Hide thinking output (still tracked in token telemetry).
    Hidden,
}

impl ThinkingDisplay {
    pub fn cycle(self) -> Self {
        match self {
            Self::Collapsed => Self::Expanded,
            Self::Expanded => Self::Hidden,
            Self::Hidden => Self::Collapsed,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Collapsed => "collapsed",
            Self::Expanded => "expanded",
            Self::Hidden => "hidden",
        }
    }
}

/// Pi-compatible reasoning/thinking level mapped to Runner's `reasoning_effort` and
/// `reasoning_budget` request fields.
#[derive(ValueEnum, Debug, Clone, Copy, PartialEq, Eq)]
pub enum ThinkingLevel {
    Off,
    Minimal,
    Low,
    Medium,
    High,
    Xhigh,
    Max,
}

impl ThinkingLevel {
    pub const ALL: [Self; 7] = [
        Self::Off,
        Self::Minimal,
        Self::Low,
        Self::Medium,
        Self::High,
        Self::Xhigh,
        Self::Max,
    ];

    pub fn parse_str(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "off" | "none" | "0" => Some(Self::Off),
            "minimal" | "min" => Some(Self::Minimal),
            "low" => Some(Self::Low),
            "medium" | "med" => Some(Self::Medium),
            "high" => Some(Self::High),
            "xhigh" | "x-high" | "very-high" => Some(Self::Xhigh),
            "max" | "unlimited" => Some(Self::Max),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Minimal => "minimal",
            Self::Low => "low",
            Self::Medium => "medium",
            Self::High => "high",
            Self::Xhigh => "xhigh",
            Self::Max => "max",
        }
    }

    /// Advances to the next thinking level in Pi's canonical cycle order.
    pub fn cycle(self) -> Self {
        match self {
            Self::Off => Self::Minimal,
            Self::Minimal => Self::Low,
            Self::Low => Self::Medium,
            Self::Medium => Self::High,
            Self::High => Self::Xhigh,
            Self::Xhigh => Self::Max,
            Self::Max => Self::Off,
        }
    }

    /// Maps the thinking level to `(reasoning_effort, reasoning_budget)` for Runner/vLLM.
    pub fn to_runner_params(self) -> (Option<&'static str>, Option<u32>) {
        match self {
            Self::Off => (Some("none"), Some(0)),
            Self::Minimal => (Some("minimal"), Some(256)),
            Self::Low => (Some("low"), Some(1024)),
            Self::Medium => (Some("medium"), Some(2048)),
            Self::High => (Some("high"), Some(4096)),
            Self::Xhigh => (Some("xhigh"), Some(8192)),
            Self::Max => (Some("xhigh"), None),
        }
    }

    /// Maps the thinking level to `(enable_thinking, reasoning_effort, reasoning_budget)` for the
    /// active backend. On Xyntetik Runner, `Off` sends explicit `enable_thinking: false` plus
    /// `reasoning_budget: 0` (omitting `reasoning_effort: "none"`, which non-Inkling Runner
    /// templates reject with 400 and which Runner automatically maps to Inkling 2's minimum
    /// effort `"none"`). On non-Runner OpenAI-compatible servers, `Off` sends both
    /// `chat_template_kwargs.enable_thinking = false` and `reasoning_effort = "none"`.
    pub fn to_request_params(self, is_runner: bool) -> (Option<bool>, Option<&'static str>, Option<u32>) {
        match self {
            Self::Off => {
                if is_runner {
                    (Some(false), None, Some(0))
                } else {
                    (Some(false), Some("none"), None)
                }
            }
            other => {
                let (effort, budget) = other.to_runner_params();
                (None, effort, budget)
            }
        }
    }

    /// Returns a model-specific caveat when `ThinkingLevel::Off` is selected on a model family
    /// that only offers reduced/minimum effort rather than disabling thinking outright.
    pub fn off_behavior_note(model: &str, is_runner: bool) -> Option<&'static str> {
        let lower = model.to_ascii_lowercase();
        if lower.contains("inkling") {
            Some("Inkling 2 maps enable_thinking=false to minimum effort (\"none\") rather than disabling thinking completely")
        } else if !is_runner {
            Some("non-Runner backend: sends reasoning_effort=none and chat_template_kwargs.enable_thinking=false (enforcement is model/server-dependent)")
        } else {
            None
        }
    }

    /// Best-effort inference from startup `reasoning_effort` and `reasoning_budget`.
    pub fn infer(effort: Option<&str>, budget: Option<u32>) -> Option<Self> {
        if budget == Some(0) {
            return Some(Self::Off);
        }
        if let Some(e) = effort {
            return match e.trim().to_ascii_lowercase().as_str() {
                "none" | "off" => Some(Self::Off),
                "minimal" => Some(Self::Minimal),
                "low" => Some(Self::Low),
                "medium" => Some(Self::Medium),
                "high" => Some(Self::High),
                "xhigh" => {
                    if budget.is_none() {
                        Some(Self::Max)
                    } else {
                        Some(Self::Xhigh)
                    }
                }
                _ => None,
            };
        }
        budget.map(|b| match b {
            0 => Self::Off,
            1..=384 => Self::Minimal,
            385..=1536 => Self::Low,
            1537..=3072 => Self::Medium,
            3073..=6144 => Self::High,
            _ => Self::Xhigh,
        })
    }
}

impl Cli {
    pub fn effective_permission_mode(&self) -> PermissionMode {
        if self.skip_permissions {
            PermissionMode::Auto
        } else {
            self.permission_mode.unwrap_or(PermissionMode::Manual)
        }
    }

    pub fn effective_thinking_display(&self) -> ThinkingDisplay {
        self.thinking_display.unwrap_or(ThinkingDisplay::Collapsed)
    }

    pub fn effective_max_steps(&self) -> usize {
        self.max_steps.unwrap_or(32)
    }

    pub fn effective_loop_guard(&self) -> bool {
        self.loop_guard && !self.no_loop_guard
    }

    pub fn effective_pin_context(&self) -> bool {
        self.pin_context && !self.no_pin_context
    }

    pub fn color_enabled(&self) -> bool {
        if self.mode != OutputMode::Text {
            return false;
        }
        match &self.no_color {
            Some(v) if !v.is_empty() && v != "0" && !v.eq_ignore_ascii_case("false") => false,
            _ => true,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::Parser;

    #[test]
    fn lsp_defaults_to_false() {
        let cli = Cli::parse_from(["deshi"]);
        assert!(!cli.lsp);
    }

    #[test]
    fn lsp_flag_enables_opt_in() {
        let cli = Cli::parse_from(["deshi", "--lsp"]);
        assert!(cli.lsp);
    }
}
