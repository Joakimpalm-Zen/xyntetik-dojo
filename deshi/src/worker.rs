use crate::runner::ToolDefinition;
use serde_json::{Value, json};

pub fn inkling(model: &str, profile: Option<&str>) -> bool {
    match profile {
        Some("inkling-2-mini") => true,
        Some("default") => false,
        _ => {
            let name = model
                .rsplit('/')
                .next()
                .unwrap_or(model)
                .to_ascii_lowercase();
            name.strip_prefix("inkling-2-mini")
                .is_some_and(|suffix| suffix.is_empty() || suffix.starts_with(['-', '.', '_']))
        }
    }
}

pub fn tools(mut tools: Vec<ToolDefinition>, mini: bool, unattended: bool) -> Vec<ToolDefinition> {
    const CORE: [&str; 4] = ["read", "bash", "edit", "write"];
    tools.retain(|d| {
        let name = d.function.name.as_str();
        (!unattended || name != "ask_user") && (!mini || CORE.contains(&name))
    });
    let jobs = ["job_poll", "job_stop"]
        .iter()
        .all(|n| tools.iter().any(|d| d.function.name == *n));
    for tool in &mut tools {
        let f = &mut tool.function;
        if f.name == "bash" && !jobs {
            f.parameters["properties"]
                .as_object_mut()
                .unwrap()
                .remove("background");
        }
        if mini && f.name == "edit" {
            f.description = "Edit a file. Match old_string exactly once, including indentation.".into();
            f.parameters["properties"]
                .as_object_mut()
                .unwrap()
                .remove("edits");
            f.parameters["required"] = json!(["path", "old_string", "new_string"]);
        }
        if mini {
            if f.name == "bash" {
                f.parameters["properties"]["fresh"]["description"] = json!("Start a fresh shell in the workspace");
            }
            for (key, prop) in f.parameters["properties"].as_object_mut().unwrap() {
                if key != "timeout_secs" && key != "fresh" {
                    prop.as_object_mut().unwrap().remove("description");
                }
            }
        }
    }
    if mini {
        tools.sort_by_key(|t| CORE.iter().position(|n| *n == t.function.name));
    }
    tools
}

pub fn refusal(
    name: &str,
    args: &Value,
    mini: bool,
    unattended: bool,
    jobs: bool,
) -> Option<&'static str> {
    match name {
        "ask_user" if unattended => {
            Some("No interactive input. Report the question to the supervisor and stop.")
        }
        "exit_plan_mode" if unattended => {
            Some("Plan approval requires the owner. Report the plan and stop.")
        }
        "edit"
            if mini
                && (args.get("edits").is_some()
                    || ["path", "old_string", "new_string"]
                        .iter()
                        .any(|k| !args[k].is_string())) =>
        {
            Some("Send one complete edit with path, old_string and new_string. No edits array.")
        }
        "bash" if !jobs && args["background"] == true => {
            Some("Background jobs are disabled. Use foreground timeout_secs up to 3600.")
        }
        _ => None,
    }
}

/// Catch repeated evidence even when the shell commands differ. Keep this
/// local to one sequence of shell calls and leave the actual output intact.
#[derive(Default)]
pub(crate) struct Inspections {
    recent: std::collections::VecDeque<String>,
    successes: usize,
    after_failure: bool,
    warned: bool,
}

impl Inspections {
    pub fn failed(&mut self) {
        *self = Self {
            after_failure: true,
            ..Self::default()
        };
    }

    pub fn repeated(&mut self, output: &str) -> bool {
        if self.warned {
            return false;
        }
        self.successes += 1;
        let Some(text) = output.strip_prefix("exit 0\n").map(str::trim_end) else {
            return false;
        };
        if text.is_empty() || text.len() > 512 {
            return false;
        }
        // Give normal verification a few steps. A failed command already
        // establishes a reason to compare the very next inspections.
        if (self.after_failure || self.successes >= 4) && self.recent.iter().any(|old| old == text) {
            self.warned = true;
            return true;
        }
        if self.recent.len() == 6 {
            self.recent.pop_front();
        }
        self.recent.push_back(text.to_owned());
        false
    }
}
