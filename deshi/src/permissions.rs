use std::path::{Path, PathBuf};

use anyhow::{Result, anyhow, ensure};
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::tools::{bash_scope_key, resolve_path_in_dirs};

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct PermissionRules {
    pub allow: Vec<String>,
    pub deny: Vec<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum RuleDecision<'a> {
    Allow,
    Deny(&'a str),
    Default,
}

enum Rule<'a> {
    Tool(&'a str),
    Bash(&'a str),
    Path(&'a Path),
    Mcp(&'a str),
}

impl<'a> Rule<'a> {
    fn parse(raw: &'a str) -> Result<Self> {
        let (kind, value) = raw.trim().split_once(':').ok_or_else(|| {
            anyhow!("Use tool:<name|prefix*>, bash:<words>, path:<prefix>, or mcp:<server>.")
        })?;
        let value = value.trim();
        ensure!(
            !value.is_empty() && !value.chars().any(char::is_control),
            "Rule value must be nonempty and single-line."
        );
        match kind {
            "tool" | "mcp" => {
                let name = value
                    .strip_suffix('*')
                    .filter(|_| kind == "tool")
                    .unwrap_or(value);
                ensure!(
                    name.bytes()
                        .all(|byte| byte.is_ascii_alphanumeric()
                            || matches!(byte, b'_' | b'-' | b'.')),
                    "Use a tool name, trailing wildcard, or exact MCP server name."
                );
                Ok(if kind == "tool" {
                    Self::Tool(value)
                } else {
                    Self::Mcp(value)
                })
            }
            "bash" => {
                ensure!(
                    bash_scope_key(value).is_some(),
                    "Bash rule prefixes accept literal command words without shell syntax."
                );
                Ok(Self::Bash(value))
            }
            "path" => {
                ensure!(
                    !value.contains('*'),
                    "Path rules use a file or directory prefix."
                );
                Ok(Self::Path(Path::new(value)))
            }
            _ => Err(anyhow!("Unknown permission rule type {kind:?}.")),
        }
    }

    fn matches(
        &self,
        cwd: &Path,
        dirs: &[PathBuf],
        tool: &str,
        mcp_server: Option<&str>,
        args: &Value,
        deny: bool,
    ) -> bool {
        match self {
            Self::Tool(pattern) => pattern
                .strip_suffix('*')
                .map_or_else(|| tool == *pattern, |prefix| tool.starts_with(prefix)),
            Self::Mcp(server) => mcp_server == Some(*server),
            Self::Bash(prefix) if tool == "bash" => {
                let Some(command) = args.get("command").and_then(Value::as_str) else {
                    return false;
                };
                if !deny && bash_scope_key(command).is_none() {
                    return false;
                }
                let mut words = command.split_whitespace();
                prefix
                    .split_whitespace()
                    .all(|word| words.next() == Some(word))
            }
            Self::Path(prefix) => path_rule_matches(cwd, dirs, tool, args, prefix, deny),
            _ => false,
        }
    }
}

impl PermissionRules {
    pub fn validate(&self) -> Result<()> {
        for rule in self.deny.iter().chain(&self.allow) {
            Rule::parse(rule)?;
        }
        Ok(())
    }

    pub(crate) fn evaluate(
        &self,
        cwd: &Path,
        dirs: &[PathBuf],
        tool: &str,
        mcp_server: Option<&str>,
        args: &Value,
    ) -> RuleDecision<'_> {
        for raw in &self.deny {
            if Rule::parse(raw).map_or(true, |rule| {
                rule.matches(cwd, dirs, tool, mcp_server, args, true)
            }) {
                return RuleDecision::Deny(raw);
            }
        }
        if self.allow.iter().any(|raw| {
            Rule::parse(raw)
                .is_ok_and(|rule| rule.matches(cwd, dirs, tool, mcp_server, args, false))
        }) {
            RuleDecision::Allow
        } else {
            RuleDecision::Default
        }
    }
}

fn path_rule_matches(
    cwd: &Path,
    dirs: &[PathBuf],
    tool: &str,
    args: &Value,
    prefix: &Path,
    deny: bool,
) -> bool {
    let recursive = matches!(tool, "glob" | "grep");
    let lsp = matches!(
        tool,
        "lsp_definition" | "lsp_references" | "lsp_hover" | "lsp_diagnostics"
    );
    if !recursive && !lsp && !matches!(tool, "read" | "outline" | "edit" | "write") {
        return false;
    }
    let raw = args.get("path").and_then(Value::as_str).unwrap_or(".");
    let default_search = recursive && matches!(raw, "" | ".");
    let primary = if default_search || lsp {
        cwd.join(raw)
    } else {
        resolve_path_in_dirs(cwd, dirs, raw)
    };
    let requested = std::iter::once(primary.as_path())
        .chain(dirs.iter().map(PathBuf::as_path).filter(|_| default_search));
    let prefix = cwd.join(prefix);
    let canonical_prefix = canonical_with_missing_children(&prefix);
    let matches = |target: &Path| {
        let overlap = |target: &Path, prefix: &Path| {
            target.starts_with(prefix) || (deny && recursive && prefix.starts_with(target))
        };
        let canonical_target = canonical_with_missing_children(target);
        (deny && overlap(target, &prefix))
            || canonical_target
                .as_deref()
                .zip(canonical_prefix.as_deref())
                .map_or(deny, |(target, prefix)| overlap(target, prefix))
    };
    if deny {
        requested.into_iter().any(matches)
    } else {
        requested.into_iter().all(matches)
    }
}

/// A file being created may not exist yet. Resolve its existing parent components
/// first; reject unresolved symlinks and ambiguous missing parent traversals.
fn canonical_with_missing_children(path: &Path) -> Option<PathBuf> {
    if let Ok(path) = path.canonicalize() {
        return Some(path);
    }
    match path.symlink_metadata() {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        _ => return None,
    }
    let mut resolved = canonical_with_missing_children(path.parent()?)?;
    resolved.push(path.file_name()?);
    Some(resolved)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn denies_precede_allows_across_tool_command_path_and_mcp_rules() {
        let root = tempfile::tempdir().unwrap();
        let rules = PermissionRules {
            allow: vec!["tool:*".into()],
            deny: vec![
                "tool:write".into(),
                "bash:git push".into(),
                "path:private".into(),
                "mcp:prod".into(),
            ],
        };
        rules.validate().unwrap();
        assert_eq!(
            rules.evaluate(root.path(), &[], "write", None, &json!({})),
            RuleDecision::Deny("tool:write")
        );
        assert_eq!(
            rules.evaluate(
                root.path(),
                &[],
                "bash",
                None,
                &json!({"command":"git push origin"})
            ),
            RuleDecision::Deny("bash:git push")
        );
        assert_eq!(
            rules.evaluate(
                root.path(),
                &[],
                "read",
                None,
                &json!({"path":"private/new.txt"})
            ),
            RuleDecision::Deny("path:private")
        );
        assert_eq!(
            rules.evaluate(root.path(), &[], "grep", None, &json!({})),
            RuleDecision::Deny("path:private")
        );
        assert_eq!(
            rules.evaluate(
                root.path(),
                &[],
                "mcp__prod__read",
                Some("prod"),
                &json!({})
            ),
            RuleDecision::Deny("mcp:prod")
        );
        assert_eq!(
            rules.evaluate(
                root.path(),
                &[],
                "bash",
                None,
                &json!({"command":"git status"})
            ),
            RuleDecision::Allow
        );
    }

    #[test]
    fn bash_allow_matches_words_and_excludes_shell_syntax() {
        let rules = PermissionRules {
            allow: vec!["bash:cargo test".into()],
            deny: vec![],
        };
        for command in ["cargo test-all", "cargo test && echo done"] {
            assert_eq!(
                rules.evaluate(
                    Path::new("."),
                    &[],
                    "bash",
                    None,
                    &json!({"command":command})
                ),
                RuleDecision::Default
            );
        }
        assert_eq!(
            rules.evaluate(
                Path::new("."),
                &[],
                "bash",
                None,
                &json!({"command":"cargo test --release"})
            ),
            RuleDecision::Allow
        );
    }

    #[cfg(unix)]
    #[test]
    fn path_deny_covers_symlink_aliases_and_unresolved_targets() {
        let root = tempfile::tempdir().unwrap();
        let private = root.path().join("private");
        std::fs::create_dir(&private).unwrap();
        std::os::unix::fs::symlink(&private, root.path().join("alias")).unwrap();
        std::os::unix::fs::symlink(private.join("new.txt"), root.path().join("future")).unwrap();

        let rules = PermissionRules {
            allow: vec!["tool:write".into()],
            deny: vec!["path:private".into()],
        };
        for path in ["alias/new.txt", "future"] {
            assert_eq!(
                rules.evaluate(root.path(), &[], "write", None, &json!({"path":path})),
                RuleDecision::Deny("path:private")
            );
        }
    }
}
