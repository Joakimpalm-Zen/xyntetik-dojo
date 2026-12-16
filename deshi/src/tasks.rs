use crate::runner::{ToolDefinition, ToolFunctionDef};
use crate::ui::{Theme, truncate_ansi};
use anyhow::{Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TaskStatus {
    Pending,
    InProgress,
    Done,
}

impl TaskStatus {
    pub fn parse_forgiving(raw: &str) -> Result<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "pending" | "todo" | "open" | "not_started" | "not started" => Ok(Self::Pending),
            "in_progress" | "in progress" | "in-progress" | "active" | "doing" | "working" => {
                Ok(Self::InProgress)
            }
            "done" | "completed" | "complete" | "finished" => Ok(Self::Done),
            other => Err(anyhow!(
                "invalid task status '{other}' (expected pending, in_progress, or done)"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Pending => "pending",
            Self::InProgress => "in_progress",
            Self::Done => "done",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TaskItem {
    pub id: String,
    pub content: String,
    pub status: TaskStatus,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct TaskList {
    pub items: Vec<TaskItem>,
}

impl TaskList {
    pub fn from_items(items: Vec<TaskItem>) -> Self {
        Self { items }
    }

    pub fn is_empty(&self) -> bool {
        self.items.is_empty()
    }

    pub fn clear(&mut self) {
        self.items.clear();
    }

    /// Parses and validates the `todo` tool's JSON arguments without mutating `self`,
    /// returning `(next_items, summary_message)` so callers can persist before committing.
    pub fn parse_tool_args(args: &Value) -> Result<(Vec<TaskItem>, String)> {
        let arr = args
            .get("tasks")
            .and_then(Value::as_array)
            .ok_or_else(|| anyhow!("Missing required array field 'tasks'"))?;

        let mut next = Vec::with_capacity(arr.len());
        for (i, entry) in arr.iter().enumerate() {
            let content = entry
                .get("content")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("Task at index {i} is missing non-empty 'content'"))?;
            let status_raw = entry
                .get("status")
                .and_then(Value::as_str)
                .unwrap_or("pending");
            let status = TaskStatus::parse_forgiving(status_raw)?;
            let id = entry
                .get("id")
                .and_then(Value::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .unwrap_or_else(|| format!("t{}", i + 1));
            next.push(TaskItem {
                id,
                content: content.to_string(),
                status,
            });
        }

        let tmp = Self::from_items(next.clone());
        let (done, in_progress, pending) = tmp.counts();
        let total = next.len();
        Ok((
            next,
            format!(
                "Updated task list ({done}/{total} done, {in_progress} in_progress, {pending} pending)."
            ),
        ))
    }

    /// Replaces the current task list from the `todo` tool's JSON arguments and returns
    /// a concise plain-text confirmation for the model.
    pub fn apply_tool_args(&mut self, args: &Value) -> Result<String> {
        let (next, msg) = Self::parse_tool_args(args)?;
        self.items = next;
        Ok(msg)
    }

    /// Returns `(done, in_progress, pending)` counts.
    pub fn counts(&self) -> (usize, usize, usize) {
        let mut done = 0;
        let mut in_progress = 0;
        let mut pending = 0;
        for item in &self.items {
            match item.status {
                TaskStatus::Done => done += 1,
                TaskStatus::InProgress => in_progress += 1,
                TaskStatus::Pending => pending += 1,
            }
        }
        (done, in_progress, pending)
    }

    pub fn active_item(&self) -> Option<&str> {
        self.items
            .iter()
            .find(|t| t.status == TaskStatus::InProgress)
            .map(|t| t.content.as_str())
    }

    pub fn format_status_summary(&self) -> Option<String> {
        if self.items.is_empty() {
            return None;
        }
        let (done, _, _) = self.counts();
        Some(format!("tasks:{done}/{}", self.items.len()))
    }

    /// Renders up to `max_rows` compact lines for display above the pinned composer.
    pub fn format_panel(&self, theme: Theme, max_width: usize, max_rows: usize) -> Vec<String> {
        if self.items.is_empty() || max_rows == 0 {
            return Vec::new();
        }
        let (done, _, _) = self.counts();
        let total = self.items.len();
        let mut lines = Vec::new();

        // Header line with progress summary.
        let header = match self.active_item() {
            Some(act) => format!(
                "{} {}",
                theme.bold(&format!("Tasks ({done}/{total})")),
                theme.dim(&format!("· {act}"))
            ),
            None => theme.bold(&format!("Tasks ({done}/{total})")),
        };
        lines.push(truncate_ansi(&header, max_width));

        if max_rows == 1 {
            return lines;
        }

        let item_slots = max_rows - 1;
        // Prioritize showing in-progress and pending tasks before older done tasks when truncated.
        let mut ordered: Vec<&TaskItem> = if self.items.len() <= item_slots {
            self.items.iter().collect()
        } else {
            let mut active_and_pending: Vec<&TaskItem> = self
                .items
                .iter()
                .filter(|t| t.status != TaskStatus::Done)
                .collect();
            let done_items: Vec<&TaskItem> = self
                .items
                .iter()
                .filter(|t| t.status == TaskStatus::Done)
                .collect();
            let mut picked = Vec::new();
            for t in done_items.into_iter().rev().take(1) {
                picked.push(t);
            }
            picked.append(&mut active_and_pending);
            picked
        };

        let hidden = self.items.len().saturating_sub(item_slots);
        if hidden > 0 && ordered.len() >= item_slots {
            ordered.truncate(item_slots.saturating_sub(1));
        }

        for item in ordered {
            let line = match item.status {
                TaskStatus::Done => format!("  {} {}", theme.green("✓"), theme.dim(&item.content)),
                TaskStatus::InProgress => {
                    format!("  {} {}", theme.bold_cyan("▸"), theme.bold(&item.content))
                }
                TaskStatus::Pending => format!("  {} {}", theme.dim("○"), item.content),
            };
            lines.push(truncate_ansi(&line, max_width));
        }

        if hidden > 0 {
            let more = self.items.len().saturating_sub(lines.len() - 1);
            if more > 0 {
                lines.push(truncate_ansi(
                    &format!("  {}", theme.dim(&format!("… (+{more} more)"))),
                    max_width,
                ));
            }
        }
        lines
    }

    /// Renders the full task checklist for `/tasks`.
    pub fn format_full(&self, theme: Theme) -> String {
        if self.items.is_empty() {
            return theme.dim("  (no tasks)").to_string();
        }
        let (done, _, _) = self.counts();
        let mut lines = vec![theme.bold(&format!("Tasks ({done}/{}):", self.items.len()))];
        for item in &self.items {
            let row = match item.status {
                TaskStatus::Done => format!(
                    "  {} {} {}",
                    theme.green("✓"),
                    theme.dim(&format!("[{}]", item.id)),
                    theme.dim(&item.content)
                ),
                TaskStatus::InProgress => format!(
                    "  {} {} {}",
                    theme.bold_cyan("▸"),
                    theme.cyan(&format!("[{}]", item.id)),
                    theme.bold(&item.content)
                ),
                TaskStatus::Pending => format!(
                    "  {} {} {}",
                    theme.dim("○"),
                    theme.dim(&format!("[{}]", item.id)),
                    item.content
                ),
            };
            lines.push(row);
        }
        lines.join("\n")
    }
}

/// Tool schema for the built-in `todo` checklist tool.
pub fn task_list_tool_definition() -> ToolDefinition {
    ToolDefinition {
        tool_type: "function".into(),
        function: ToolFunctionDef {
            name: "todo".into(),
            description: "Write or update the session's short task checklist to track multi-step work. Each call replaces the list with current statuses (pending, in_progress, done). Keep only one item in_progress at a time.".into(),
            parameters: json!({
                "type": "object",
                "properties": {
                    "tasks": {
                        "type": "array",
                        "description": "Ordered list of task items.",
                        "items": {
                            "type": "object",
                            "properties": {
                                "id": { "type": "string", "description": "Optional short stable id (e.g. t1, t2)." },
                                "content": { "type": "string", "description": "Concise task description." },
                                "status": {
                                    "type": "string",
                                    "enum": ["pending", "in_progress", "done"]
                                }
                            },
                            "required": ["content", "status"]
                        }
                    }
                },
                "required": ["tasks"]
            }),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn task_list_parses_updates_counts_and_renders() {
        let mut list = TaskList::default();
        let msg = list
            .apply_tool_args(&json!({
                "tasks": [
                    {"id": "1", "content": "Inspect parser", "status": "done"},
                    {"content": "Fix edge case", "status": "in progress"},
                    {"content": "Run cargo test", "status": "pending"}
                ]
            }))
            .unwrap();
        assert!(msg.contains("1/3 done"));
        assert_eq!(list.counts(), (1, 1, 1));
        assert_eq!(list.active_item(), Some("Fix edge case"));
        assert_eq!(list.items[1].id, "t2");
        assert_eq!(list.format_status_summary().as_deref(), Some("tasks:1/3"));

        let panel = list.format_panel(Theme::new(false), 80, 4);
        assert_eq!(panel.len(), 4);
        assert!(panel[0].contains("Tasks (1/3)"));
        assert!(panel[2].contains("Fix edge case"));

        // Invalid status errors cleanly without mutating the existing list.
        assert!(list
            .apply_tool_args(&json!({"tasks": [{"content": "bad", "status": "unknown"}]}))
            .is_err());
        assert_eq!(list.items.len(), 3);
    }
}
