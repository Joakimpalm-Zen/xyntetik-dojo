use crate::hooks::{HookDialect, HookRule, HooksConfig};
use crate::mcp::McpServerSpec;
use anyhow::{Context, Result, bail};
use serde_json::Value;
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy)]
pub(crate) enum ConfigSource {
    Claude,
    Codex,
}

impl ConfigSource {
    pub(crate) const ALL: [Self; 2] = [Self::Claude, Self::Codex];

    fn filename(self) -> &'static str {
        match self {
            Self::Claude => "claude.json",
            Self::Codex => "codex.json",
        }
    }

    pub(crate) fn path(self, home: &Path, project: &Path) -> PathBuf {
        let project = project
            .canonicalize()
            .unwrap_or_else(|_| project.to_path_buf());
        home.join(".dojo/imported-config")
            .join(crate::session::session_slug_for(&project))
            .join(self.filename())
    }
}

#[derive(Default)]
pub(crate) struct ImportedConfig {
    pub(crate) servers: BTreeMap<String, McpServerSpec>,
    pub(crate) hooks: HooksConfig,
    pub(crate) warnings: Vec<String>,
}

impl ImportedConfig {
    pub(crate) fn discover(
        project: &Path,
        home: &Path,
        codex_home: &Path,
        source: ConfigSource,
        project_trusted: bool,
    ) -> Result<Self> {
        if !project_trusted {
            bail!("Importing executable configuration requires project trust.");
        }
        let mut result = Self::default();
        match source {
            ConfigSource::Claude => {
                if let Some(config) = read_json(&home.join(".claude.json"))? {
                    result.read_servers(config.get("mcpServers"), "Claude Code");
                    if let Some(project_config) = config
                        .get("projects")
                        .and_then(|projects| projects.get(project.to_string_lossy().as_ref()))
                    {
                        result
                            .read_servers(project_config.get("mcpServers"), "Claude Code project");
                    }
                }
                if let Some(config) = read_json(&project.join(".mcp.json"))? {
                    result.read_servers(config.get("mcpServers"), "Claude Code project");
                }
                let mut hooks_disabled = false;
                for path in [
                    home.join(".claude/settings.json"),
                    project.join(".claude/settings.json"),
                    project.join(".claude/settings.local.json"),
                ] {
                    if let Some(config) = read_json(&path)? {
                        hooks_disabled |=
                            config.get("disableAllHooks").and_then(Value::as_bool) == Some(true);
                        result.read_hooks(config.get("hooks"), "Claude Code");
                    }
                }
                if hooks_disabled {
                    result.hooks = HooksConfig::default();
                    result
                        .warnings
                        .push("Claude Code hooks are disabled in source settings.".into());
                }
            }
            ConfigSource::Codex => {
                for directory in [codex_home.to_path_buf(), project.join(".codex")] {
                    if let Some(raw) = read_optional(&directory.join("config.toml"))? {
                        let tree: toml::Value = toml::from_str(&raw).with_context(|| {
                            format!(
                                "Invalid TOML in {}",
                                directory.join("config.toml").display()
                            )
                        })?;
                        let config = serde_json::to_value(tree)?;
                        result.read_servers(config.get("mcp_servers"), "Codex");
                        result.read_hooks(config.get("hooks"), "Codex");
                    }
                    if let Some(config) = read_json(&directory.join("hooks.json"))? {
                        result.read_hooks(config.get("hooks"), "Codex");
                    }
                }
            }
        }
        Ok(result)
    }

    pub(crate) fn save(&self, home: &Path, project: &Path, source: ConfigSource) -> Result<()> {
        let path = source.path(home, project);
        let parent = path
            .parent()
            .context("Imported settings path has no parent")?;
        fs::create_dir_all(parent)?;
        let mut contents = serde_json::to_value(&self.hooks)?;
        contents["mcpServers"] = serde_json::to_value(&self.servers)?;
        let mut file = tempfile::NamedTempFile::new_in(parent)?;
        serde_json::to_writer_pretty(file.as_file_mut(), &contents)?;
        writeln!(file)?;
        file.as_file().sync_all()?;
        file.persist(path)?;
        Ok(())
    }

    fn read_servers(&mut self, servers: Option<&Value>, source: &str) {
        let Some(servers) = servers.and_then(Value::as_object) else {
            return;
        };
        for (name, server) in servers {
            // A disabled or restricted source must not become an unrestricted Deshi server.
            if server.get("enabled").and_then(Value::as_bool) == Some(false) {
                self.servers.remove(name);
                continue;
            }
            let unsupported = [
                "url",
                "cwd",
                "environment_id",
                "enabled_tools",
                "disabled_tools",
                "tools",
                "env_vars",
                "default_tools_approval_mode",
                "omit_tools_from",
            ];
            let unknown_transport = server
                .get("type")
                .and_then(Value::as_str)
                .is_some_and(|kind| kind != "stdio");
            let spec = serde_json::from_value::<McpServerSpec>(server.clone());
            match spec {
                Ok(spec)
                    if !spec.command.trim().is_empty()
                        && !unknown_transport
                        && unsupported.iter().all(|key| server.get(key).is_none()) =>
                {
                    self.servers.insert(name.clone(), spec);
                }
                _ => {
                    self.servers.remove(name);
                    self.warnings.push(format!(
                        "{source} MCP server {name:?} uses an unsupported launch or tool policy."
                    ));
                }
            }
        }
    }

    fn read_hooks(&mut self, hooks: Option<&Value>, source: &str) {
        let Some(hooks) = hooks.and_then(Value::as_object) else {
            return;
        };
        let dialect = if source == "Codex" {
            HookDialect::Codex
        } else {
            HookDialect::Claude
        };
        for (event, groups) in hooks {
            let Some(target) = hook_rules(&mut self.hooks, event) else {
                self.warnings
                    .push(format!("{source} event {event:?} has no Deshi equivalent."));
                continue;
            };
            let Some(groups) = groups.as_array() else {
                continue;
            };
            for group in groups {
                let matcher = group.get("matcher").and_then(Value::as_str).unwrap_or("");
                let Some(tools) = tool_matcher(event, matcher) else {
                    self.warnings.push(format!(
                        "{source} {event} matcher {matcher:?} has no exact Deshi equivalent."
                    ));
                    continue;
                };
                let Some(entries) = group.get("hooks").and_then(Value::as_array) else {
                    continue;
                };
                for entry in entries {
                    let command = entry.get("command").and_then(Value::as_str);
                    if entry.get("type").and_then(Value::as_str) != Some("command")
                        || entry.get("async").and_then(Value::as_bool) == Some(true)
                        || entry.get("if").is_some()
                    {
                        self.warnings
                            .push(format!("{source} {event} contains an unsupported hook."));
                        continue;
                    }
                    let Some(command) = command.filter(|command| !command.trim().is_empty()) else {
                        continue;
                    };
                    let timeout_secs = entry.get("timeout").and_then(Value::as_u64).unwrap_or(15);
                    for tool in &tools {
                        if !target.iter().any(|rule| {
                            rule.tool == *tool
                                && rule.command == command
                                && rule.timeout_secs == timeout_secs
                        }) {
                            target.push(HookRule {
                                tool: tool.to_string(),
                                command: command.to_string(),
                                timeout_secs,
                                dialect: Some(dialect),
                            });
                        }
                    }
                }
            }
        }
    }
}

fn read_optional(path: &Path) -> Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(text) => Ok(Some(text)),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(error) => Err(error).with_context(|| format!("Could not read {}", path.display())),
    }
}

fn read_json(path: &Path) -> Result<Option<Value>> {
    read_optional(path)?
        .map(|raw| {
            serde_json::from_str(&raw)
                .with_context(|| format!("Invalid JSON in {}", path.display()))
        })
        .transpose()
}

fn hook_rules<'a>(hooks: &'a mut HooksConfig, event: &str) -> Option<&'a mut Vec<HookRule>> {
    match event {
        "PreToolUse" => Some(&mut hooks.pre_tool_use),
        "PostToolUse" => Some(&mut hooks.post_tool_use),
        "SessionStart" => Some(&mut hooks.session_start),
        "UserPromptSubmit" => Some(&mut hooks.user_prompt_submit),
        "Stop" => Some(&mut hooks.stop),
        "PreCompact" => Some(&mut hooks.pre_compact),
        "Notification" => Some(&mut hooks.notification),
        _ => None,
    }
}

fn tool_matcher<'a>(event: &str, matcher: &'a str) -> Option<Vec<&'a str>> {
    if matches!(matcher, "" | "*" | ".*") {
        return Some(vec!["*"]);
    }
    if !matches!(event, "PreToolUse" | "PostToolUse") {
        return None;
    }
    matcher
        .split('|')
        .map(|tool| match tool {
            "Bash" | "bash" | "shell_command" | "exec_command" => Some("bash"),
            "Read" | "read" => Some("read"),
            "Edit" | "edit" => Some("edit"),
            "Write" | "write" => Some("write"),
            "Grep" | "grep" => Some("grep"),
            "Glob" | "glob" => Some("glob"),
            other
                if other.starts_with("mcp__")
                    && other
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || c == b'_') =>
            {
                Some(other)
            }
            _ => None,
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[tokio::test]
    async fn saves_project_scoped_snapshot_and_preserves_imported_hook_denials() {
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        let settings = home.path().join(".claude");
        fs::create_dir(&settings).unwrap();
        let command = r#"body=$(cat); case "$body" in *'"tool_name":"Bash"'*) echo '{"hookSpecificOutput":{"permissionDecision":"deny","permissionDecisionReason":"denied by source"}}';; esac"#;
        fs::write(
            settings.join("settings.json"),
            json!({"hooks": {"PreToolUse": [
                {"matcher":"Bash", "hooks":[{"type":"command","command":command}]}
            ]}})
            .to_string(),
        )
        .unwrap();

        let source = ConfigSource::Claude;
        let config =
            ImportedConfig::discover(project.path(), home.path(), home.path(), source, true)
                .unwrap();
        config.save(home.path(), project.path(), source).unwrap();
        let path = source.path(home.path(), project.path());
        assert!(path.starts_with(home.path()));
        let hooks = HooksConfig::load_with_trust(project.path(), Some(&path), false);
        let outcome = hooks
            .run_pre_tool_use(project.path(), "bash", &json!({"command":"true"}))
            .await;
        assert!(!outcome.allowed);
        assert!(outcome.message.unwrap().contains("denied by source"));

        ImportedConfig::default()
            .save(home.path(), project.path(), source)
            .unwrap();
        let raw = fs::read_to_string(path).unwrap();
        assert_eq!(
            serde_json::from_str::<HooksConfig>(&raw)
                .unwrap()
                .total_rules(),
            0
        );
        assert!(
            serde_json::from_str::<crate::mcp::McpConfigFile>(&raw)
                .unwrap()
                .mcp_servers
                .is_empty()
        );
    }

    #[tokio::test]
    async fn claude_hook_script_receives_project_dir_and_requests_confirmation() {
        let project = tempfile::tempdir().unwrap();
        let hooks_dir = project.path().join(".claude/hooks");
        fs::create_dir_all(&hooks_dir).unwrap();
        fs::write(
            hooks_dir.join("check.sh"),
            r#"printf '%s' '{"hookSpecificOutput":{"permissionDecision":"ask"}}'
printf '%s' 'diagnostic on stderr' >&2
"#,
        )
        .unwrap();
        fs::write(
            project.path().join(".claude/settings.json"),
            json!({"hooks": {"PreToolUse": [{
                "matcher": "Bash",
                "hooks": [{"type":"command","command":r#"sh "$CLAUDE_PROJECT_DIR"/.claude/hooks/check.sh"#}]
            }]}}).to_string(),
        ).unwrap();
        let config = ImportedConfig::discover(
            project.path(),
            project.path(),
            project.path(),
            ConfigSource::Claude,
            true,
        )
        .unwrap();
        let outcome = config
            .hooks
            .run_pre_tool_use(project.path(), "bash", &json!({"command":"true"}))
            .await;
        assert!(outcome.allowed);
        assert!(outcome.requires_confirmation);
    }

    #[test]
    fn refuses_untrusted_discovery_before_reading_sources() {
        let project = tempfile::tempdir().unwrap();
        fs::write(project.path().join(".mcp.json"), "invalid json").unwrap();
        let result = ImportedConfig::discover(
            project.path(),
            project.path(),
            project.path(),
            ConfigSource::Claude,
            false,
        );
        assert!(
            result
                .err()
                .unwrap()
                .to_string()
                .contains("requires project trust")
        );
    }

    #[test]
    fn reads_codex_stdio_and_compatible_hooks_without_widening_policy() {
        let home = tempfile::tempdir().unwrap();
        let project = tempfile::tempdir().unwrap();
        fs::write(
            home.path().join("config.toml"),
            r#"
[mcp_servers.docs]
command = "server"
args = ["--stdio"]
[mcp_servers.restricted]
command = "server"
disabled_tools = ["write"]
[mcp_servers.remote]
url = "https://example.com/mcp"
"#,
        )
        .unwrap();
        fs::write(home.path().join("hooks.json"), json!({ "hooks": {
            "PreToolUse": [
                {"matcher":"Bash|Read", "hooks":[{"type":"command","command":"validate","timeout":8}]},
                {"matcher":"shell_.*", "hooks":[{"type":"command","command":"skip"}]}
            ]
        }}).to_string()).unwrap();
        let result = ImportedConfig::discover(
            project.path(),
            home.path(),
            home.path(),
            ConfigSource::Codex,
            true,
        )
        .unwrap();
        assert_eq!(result.servers.keys().collect::<Vec<_>>(), ["docs"]);
        assert_eq!(result.servers["docs"].args, ["--stdio"]);
        assert_eq!(
            result
                .hooks
                .pre_tool_use
                .iter()
                .map(|rule| rule.tool.as_str())
                .collect::<Vec<_>>(),
            ["bash", "read"]
        );
        assert_eq!(result.hooks.pre_tool_use[0].timeout_secs, 8);
        assert_eq!(result.warnings.len(), 3);
    }
}
