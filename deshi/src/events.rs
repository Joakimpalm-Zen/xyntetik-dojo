use crate::telemetry::{SessionMetrics, TurnMetrics};
use serde::Serialize;
use std::io::{self, Write};

/// One terminal state per accepted tool call. A shell exit alone says
/// nothing about file contents.
#[derive(Debug, Copy, Clone, PartialEq, Eq, Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ToolStatus {
    Success, Changed, Rewritten, Unchanged, Invalid, Refused, Failed, Cancelled, Interrupted,
}

impl From<ToolStatus> for &'static str {
    fn from(status: ToolStatus) -> Self {
        match status {
            ToolStatus::Success => "success",
            ToolStatus::Changed => "changed",
            ToolStatus::Rewritten => "rewritten",
            ToolStatus::Unchanged => "unchanged",
            ToolStatus::Invalid => "invalid",
            ToolStatus::Refused => "refused",
            ToolStatus::Failed => "failed",
            ToolStatus::Cancelled => "cancelled",
            ToolStatus::Interrupted => "interrupted",
        }
    }
}

impl ToolStatus {
    pub fn completed(ok: bool) -> Self {
        if ok { Self::Success } else { Self::Failed }
    }

    pub fn ok(self) -> bool {
        matches!(self, Self::Success | Self::Changed | Self::Rewritten)
    }

    pub fn dispatched(self) -> bool {
        !matches!(self, Self::Refused | Self::Invalid | Self::Cancelled)
    }

    pub fn effect(self, name: &str) -> &'static str {
        match self {
            Self::Refused | Self::Invalid | Self::Cancelled => "none",
            Self::Changed => "changed",
            Self::Unchanged | Self::Rewritten => "unchanged",
            Self::Success | Self::Failed if matches!(name, "read" | "outline" | "grep" | "glob") => "none",
            _ => "unknown",
        }
    }
}

#[derive(Debug, Default, Copy, Clone, Serialize, serde::Deserialize)]
pub struct EditCounts {
    pub attempts: u64,
    pub invalid: u64,
    pub refused: u64,
    pub cancelled: u64,
    pub failed: u64,
    pub unchanged: u64,
    pub changed: u64,
}

impl EditCounts {
    pub fn record(&mut self, status: ToolStatus) {
        match status {
            ToolStatus::Invalid => self.invalid += 1,
            ToolStatus::Refused => self.refused += 1,
            ToolStatus::Cancelled | ToolStatus::Interrupted => self.cancelled += 1,
            ToolStatus::Unchanged | ToolStatus::Rewritten => self.unchanged += 1,
            ToolStatus::Changed => self.changed += 1,
            ToolStatus::Failed => self.failed += 1,
            // Without byte evidence, leave an unmatched emission so the
            // evaluator reports unknown instead of guessing at a change.
            ToolStatus::Success => return,
        }
        self.attempts += 1;
    }

    pub fn failures(self) -> u64 { self.attempts - self.changed }
}

/// Structured NDJSON events emitted when running with `--mode json`.
#[derive(Debug, Clone, Serialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HarnessEvent {
    SessionStart {
        session_id: String,
        model: String,
        is_runner: bool,
        context_window: u32,
        tools: Vec<String>,
    },
    ThinkingDelta {
        delta: String,
    },
    TextDelta {
        delta: String,
    },
    ToolCall {
        id: String,
        name: String,
        arguments: String,
    },
    ToolResult {
        id: String,
        name: String,
        ok: bool,
        status: ToolStatus,
        dispatched: bool,
        effect: &'static str,
        summary: String,
    },
    TurnMetrics {
        metrics: TurnMetrics,
    },
    Stopped {
        reason: String,
        count: usize,
        limit: usize,
        message: String,
    },
    AgentEnd {
        turns: u64,
    },
    StructuredOutput {
        data: serde_json::Value,
    },
    Response {
        #[serde(skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        command: String,
        success: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        data: Option<serde_json::Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        error: Option<String>,
    },
    SessionSummary {
        session_id: String,
        model: String,
        metrics: SessionMetrics,
    },
    Error {
        message: String,
    },
}

pub fn emit_ndjson(val: &impl Serialize) {
    if let Ok(line) = serde_json::to_string(val) {
        let mut out = io::stdout().lock();
        let _ = writeln!(out, "{line}");
        let _ = out.flush();
    }
}
