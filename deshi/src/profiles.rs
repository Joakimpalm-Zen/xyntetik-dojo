//! Named agent profiles for `--agent <name>` and isolated `subagent` sub-turns.
//!
//! Profiles define a system prompt, an explicit tool allowlist, and an optional model
//! override. Built-in profiles (`reviewer`, `tester`, `researcher`) are always available
//! and may be extended or overridden by Markdown (YAML frontmatter) or JSON files under
//! `~/.dojo/agents`, `~/.claude/agents`, and (when project trust is enabled)
//! `<cwd>/.dojo/agents` and `<cwd>/.claude/agents`.

use crate::runner::{ToolDefinition, ToolFunctionDef};
use anyhow::{Result, anyhow};
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::collections::BTreeMap;
use std::fs;
use std::path::{Path, PathBuf};

pub const SUBAGENT_TOOL_NAME: &str = "subagent";
pub const DEFAULT_SUBAGENT_MAX_STEPS: usize = 8;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct AgentProfile {
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub system_prompt: String,
    /// Allowlisted tool names for this profile.
    #[serde(default)]
    pub tools: Vec<String>,
    /// Optional model ID override (uses session model when omitted).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Optional step cap when invoked as a sub-agent (defaults to 8).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub max_steps: Option<usize>,
    /// Source file path (`None` for built-in profiles).
    #[serde(skip)]
    pub source: Option<PathBuf>,
}

impl AgentProfile {
    pub fn effective_tools(&self) -> Vec<String> {
        if self.tools.is_empty() {
            vec![
                "outline".into(),
                "read".into(),
                "grep".into(),
                "glob".into(),
            ]
        } else {
            self.tools
                .iter()
                .map(|t| t.trim().to_string())
                .filter(|t| !t.is_empty() && t != SUBAGENT_TOOL_NAME)
                .collect()
        }
    }

    pub fn effective_max_steps(&self) -> usize {
        self.max_steps.unwrap_or(DEFAULT_SUBAGENT_MAX_STEPS).clamp(1, 24)
    }
}

#[derive(Debug, Clone, Default)]
pub struct ProfileRegistry {
    pub profiles: BTreeMap<String, AgentProfile>,
}

impl ProfileRegistry {
    /// Discovers built-in, global (`~/.dojo/agents`, `~/.claude/agents`), and optionally
    /// project-local (`<cwd>/.dojo/agents`, `<cwd>/.claude/agents` when `include_project`
    /// is true) agent profiles.
    pub fn discover(cwd: &Path, include_project: bool) -> Self {
        let mut reg = Self::default();
        for p in builtin_profiles() {
            reg.profiles.insert(p.name.clone(), p);
        }

        let mut dirs = Vec::new();
        if let Some(home) = dirs::home_dir() {
            dirs.push(home.join(".dojo").join("agents"));
            dirs.push(home.join(".claude").join("agents"));
        }
        if include_project {
            dirs.push(cwd.join(".dojo").join("agents"));
            dirs.push(cwd.join(".claude").join("agents"));
        }

        for dir in dirs {
            load_profiles_from_dir(&dir, &mut reg.profiles);
        }
        reg
    }

    pub fn get(&self, name: &str) -> Option<&AgentProfile> {
        let key = name.trim();
        self.profiles.get(key).or_else(|| {
            let lower = key.to_ascii_lowercase();
            self.profiles
                .values()
                .find(|p| p.name.to_ascii_lowercase() == lower)
        })
    }

    pub fn names(&self) -> Vec<String> {
        self.profiles.keys().cloned().collect()
    }

    pub fn require(&self, name: &str) -> Result<&AgentProfile> {
        self.get(name).ok_or_else(|| {
            anyhow!(
                "Unknown agent profile '{}' (available: {})",
                name,
                self.names().join(", ")
            )
        })
    }

    /// Builds the `subagent` tool definition advertising all discovered profiles.
    pub fn subagent_tool_definition(&self) -> ToolDefinition {
        let catalog: Vec<String> = self
            .profiles
            .values()
            .map(|p| {
                let model_tag = p
                    .model
                    .as_deref()
                    .map(|m| format!(", model={m}"))
                    .unwrap_or_default();
                format!(
                    "{} ({}; tools=[{}]{})",
                    p.name,
                    p.description,
                    p.effective_tools().join(","),
                    model_tag
                )
            })
            .collect();
        let names: Vec<String> = self.names();
        ToolDefinition {
            tool_type: "function".into(),
            function: ToolFunctionDef {
                name: SUBAGENT_TOOL_NAME.into(),
                description: format!(
                    "Delegate a focused task to a named agent profile in an isolated sub-turn with its own context. Available profiles: {}.",
                    catalog.join(" | ")
                ),
                parameters: json!({
                    "type": "object",
                    "properties": {
                        "agent": {
                            "type": "string",
                            "enum": names,
                            "description": "Name of the agent profile to run"
                        },
                        "prompt": {
                            "type": "string",
                            "description": "Clear, self-contained task or question for the sub-agent"
                        },
                        "path": {
                            "type": "string",
                            "description": "Optional focus file or directory path"
                        }
                    },
                    "required": ["agent", "prompt"]
                }),
            },
        }
    }

    pub fn format_list(&self) -> String {
        let mut out = String::new();
        for p in self.profiles.values() {
            let src = p
                .source
                .as_ref()
                .map(|s| s.display().to_string())
                .unwrap_or_else(|| "built-in".to_string());
            let model = p.model.as_deref().unwrap_or("session default");
            out.push_str(&format!(
                "  {:<14} tools:[{}]  model:{}  ({})\n                 {}\n",
                p.name,
                p.effective_tools().join(","),
                model,
                src,
                p.description
            ));
        }
        out
    }
}

pub fn builtin_profiles() -> Vec<AgentProfile> {
    vec![
        AgentProfile {
            name: "reviewer".into(),
            description: "Read-only code reviewer focused on bugs, regressions, and edge cases".into(),
            system_prompt: "You are a strict read-only code reviewer. Inspect the relevant code \
                            with outline, read, grep, and glob. Report only substantive bugs, \
                            correctness issues, regressions, security flaws, or missing tests with \
                            exact file:line references. Never suggest edits unless asked."
                .into(),
            tools: vec!["outline".into(), "read".into(), "grep".into(), "glob".into()],
            model: None,
            max_steps: Some(8),
            source: None,
        },
        AgentProfile {
            name: "tester".into(),
            description: "Verification specialist that runs tests and pinpoints failing assertions".into(),
            system_prompt: "You are a focused test and verification specialist. Use read, grep, \
                            glob, outline, and bash to run targeted test suites, reproduce bugs, \
                            and report exact commands, pass/fail counts, and root causes concisely."
                .into(),
            tools: vec![
                "outline".into(),
                "read".into(),
                "grep".into(),
                "glob".into(),
                "bash".into(),
            ],
            model: None,
            max_steps: Some(8),
            source: None,
        },
        AgentProfile {
            name: "researcher".into(),
            description: "Read-only codebase researcher returning concise architecture notes".into(),
            system_prompt: "You are a read-only codebase researcher. Use outline, read, grep, and \
                            glob to trace symbols, architecture, and call sites, returning concise \
                            factual summaries with exact file:line citations."
                .into(),
            tools: vec!["outline".into(), "read".into(), "grep".into(), "glob".into()],
            model: None,
            max_steps: Some(8),
            source: None,
        },
    ]
}

fn load_profiles_from_dir(dir: &Path, out: &mut BTreeMap<String, AgentProfile>) {
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let path = entry.path();
        if !path.is_file() {
            continue;
        }
        let ext = path
            .extension()
            .and_then(|s| s.to_str())
            .map(|s| s.to_ascii_lowercase())
            .unwrap_or_default();
        let parsed = match ext.as_str() {
            "md" => parse_markdown_profile(&path),
            "json" => parse_json_profile(&path),
            _ => None,
        };
        if let Some(profile) = parsed {
            out.insert(profile.name.clone(), profile);
        }
    }
}

fn parse_json_profile(path: &Path) -> Option<AgentProfile> {
    let raw = fs::read_to_string(path).ok()?;
    let mut profile: AgentProfile = serde_json::from_str(&raw).ok()?;
    if profile.name.trim().is_empty() {
        profile.name = path.file_stem()?.to_str()?.to_string();
    }
    if profile.system_prompt.trim().is_empty() {
        return None;
    }
    profile.source = Some(path.to_path_buf());
    Some(profile)
}

fn parse_markdown_profile(path: &Path) -> Option<AgentProfile> {
    let raw = fs::read_to_string(path).ok()?;
    let (fm, body) = parse_frontmatter(&raw);
    let system_prompt = body.trim().to_string();
    if system_prompt.is_empty() {
        return None;
    }
    let fallback_name = path.file_stem()?.to_str()?.to_string();
    let name = fm
        .get("name")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_name);
    let description = fm
        .get("description")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| {
            system_prompt
                .lines()
                .find(|l| !l.trim().is_empty())
                .unwrap_or("Custom agent profile")
                .chars()
                .take(80)
                .collect()
        });
    let tools = fm
        .get("tools")
        .map(|s| parse_tools_list(s))
        .unwrap_or_default();
    let model = fm
        .get("model")
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let max_steps = fm
        .get("max_steps")
        .and_then(|s| s.trim().parse::<usize>().ok());

    Some(AgentProfile {
        name,
        description,
        system_prompt,
        tools,
        model,
        max_steps,
        source: Some(path.to_path_buf()),
    })
}

fn parse_tools_list(raw: &str) -> Vec<String> {
    let trimmed = raw.trim().trim_start_matches('[').trim_end_matches(']');
    trimmed
        .split(',')
        .map(|s| s.trim().trim_matches(|c| c == '"' || c == '\'').to_string())
        .filter(|s| !s.is_empty())
        .collect()
}

fn parse_frontmatter(raw: &str) -> (BTreeMap<String, String>, String) {
    let mut map = BTreeMap::new();
    let normalized = raw.replace("\r\n", "\n");
    if let Some(rest) = normalized.strip_prefix("---\n") {
        if let Some(end) = rest.find("\n---") {
            let fm_block = &rest[..end];
            let body = rest[end + 4..].trim_start_matches('\n').to_string();
            for line in fm_block.lines() {
                if let Some((k, v)) = line.split_once(':') {
                    let key = k.trim().to_ascii_lowercase();
                    let val = v.trim().trim_matches(|c| c == '"' || c == '\'').to_string();
                    if !key.is_empty() && !val.is_empty() {
                        map.insert(key, val);
                    }
                }
            }
            return (map, body);
        }
    }
    (map, normalized)
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn discovers_builtin_and_trusted_custom_profiles_only() {
        let dir = tempdir().unwrap();
        let agents_dir = dir.path().join(".dojo").join("agents");
        fs::create_dir_all(&agents_dir).unwrap();

        fs::write(
            agents_dir.join("security.md"),
            "---\nname: security\ndescription: Security auditor\ntools: read, grep\nmodel: kvist-70b\nmax_steps: 4\n---\nAudit code for injection flaws.\n",
        )
        .unwrap();

        let untrusted = ProfileRegistry::discover(dir.path(), false);
        assert!(untrusted.get("reviewer").is_some());
        assert!(untrusted.get("tester").is_some());
        assert!(untrusted.get("security").is_none());

        let trusted = ProfileRegistry::discover(dir.path(), true);
        let sec = trusted.get("security").expect("custom profile loaded when trusted");
        assert_eq!(sec.description, "Security auditor");
        assert_eq!(sec.effective_tools(), vec!["read", "grep"]);
        assert_eq!(sec.model.as_deref(), Some("kvist-70b"));
        assert_eq!(sec.effective_max_steps(), 4);
        assert!(sec.system_prompt.contains("Audit code"));

        let tool_def = trusted.subagent_tool_definition();
        assert_eq!(tool_def.function.name, "subagent");
        assert!(tool_def.function.description.contains("security"));
    }
}
