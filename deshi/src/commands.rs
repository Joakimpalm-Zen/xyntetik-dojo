//! The interactive slash commands: one table for `/help` and for completion in the composer.
//!
//! `handle_slash_command` in `agent.rs` dispatches these names. A test there checks that each
//! dispatched name has an entry here and that each entry is dispatched.

use crate::skills::ResourcePack;

/// One usage line of a command: its arguments and what that form does.
pub struct Form {
    pub args: &'static str,
    pub help: &'static str,
}

/// A built-in slash command.
pub struct Command {
    /// The name typed, with its leading slash.
    pub name: &'static str,
    /// Other names that run the same command.
    pub aliases: &'static [&'static str],
    /// Usage lines for `/help`. The first line's help is the one-line help in completion.
    pub forms: &'static [Form],
}

const fn form(args: &'static str, help: &'static str) -> Form {
    Form { args, help }
}

/// Every built-in command, in the order `/help` lists them.
pub const COMMANDS: &[Command] = &[
    Command {
        name: "/stats",
        aliases: &[],
        forms: &[form("", "Show tok/s and cumulative token telemetry")],
    },
    Command {
        name: "/context",
        aliases: &["/ctx"],
        forms: &[form("[N|json]", "Show what fills the context window")],
    },
    Command {
        name: "/tasks",
        aliases: &[],
        forms: &[form("[clear]", "Show or clear the active task checklist")],
    },
    Command {
        name: "/goal",
        aliases: &[],
        forms: &[
            form(
                "[--verify CMD|--reviewer] [budgets] <objective>",
                "Start a verified goal",
            ),
            form("pause|resume|clear|status", "Manage the active goal"),
        ],
    },
    Command {
        name: "/memory",
        aliases: &[],
        forms: &[form(
            "[list|show|delete|clear|path]",
            "Inspect or manage persistent project memory",
        )],
    },
    Command {
        name: "/think",
        aliases: &[],
        forms: &[form(
            "[collapsed|expanded|hidden]",
            "Control how thinking is displayed",
        )],
    },
    Command {
        name: "/thinking",
        aliases: &[],
        forms: &[form(
            "[off..max|cycle|default]",
            "Change the reasoning level (also Shift+Tab)",
        )],
    },
    Command {
        name: "/mode",
        aliases: &[],
        forms: &[form(
            "[plan|manual|accept-edits|auto-review|auto]",
            "Switch tool permission mode",
        )],
    },
    Command {
        name: "/permissions",
        aliases: &[],
        forms: &[form(
            "[project] [allow|deny|remove-allow|remove-deny RULE]",
            "View or edit persistent rules",
        )],
    },
    Command {
        name: "/plan",
        aliases: &[],
        forms: &[
            form(
                "[show|approve|edit|clear]",
                "Enter plan mode or inspect, approve or edit the plan",
            ),
            form(
                "approve [mode] --goal [verifier and budget options]",
                "Approve and start a verified goal",
            ),
            form(
                "run [verifier and budget options]",
                "Start a goal from the approved plan",
            ),
        ],
    },
    Command {
        name: "/model",
        aliases: &[],
        forms: &[form(
            "[primary|helper] [name|number]",
            "List and select primary or helper models",
        )],
    },
    Command {
        name: "/settings",
        aliases: &[],
        forms: &[form(
            "[set|unset|project ...]",
            "Inspect or persist ~/.dojo/deshi.json settings",
        )],
    },
    Command {
        name: "/trust",
        aliases: &[],
        forms: &[form(
            "[on|off|reset]",
            "Inspect or persist the project trust decision",
        )],
    },
    Command {
        name: "/reload",
        aliases: &[],
        forms: &[form(
            "",
            "Reload settings, keybindings, hooks, skills and templates",
        )],
    },
    Command {
        name: "/init",
        aliases: &[],
        forms: &[form(
            "[--yes]",
            "Explore the repo read-only and write AGENTS.md (diff approval)",
        )],
    },
    Command {
        name: "/doctor",
        aliases: &[],
        forms: &[form(
            "",
            "Check Runner, model, MCP servers, hooks, skills and Dojo bus",
        )],
    },
    Command {
        name: "/review",
        aliases: &[],
        forms: &[form(
            "[base] [focus]",
            "Review the working diff or a branch read-only",
        )],
    },
    Command {
        name: "/side",
        aliases: &[],
        forms: &[form(
            "[--profile P] [--model M] <question>",
            "Run an isolated read-only side turn",
        )],
    },
    Command {
        name: "/btw",
        aliases: &[],
        forms: &[form(
            "[--model <id>] <question>",
            "Ask a side question that stays out of main history",
        )],
    },
    Command {
        name: "/advisor",
        aliases: &[],
        forms: &[form(
            "[--profile P] [--model M] [focus]",
            "Get a read-only second opinion (reviewer by default)",
        )],
    },
    Command {
        name: "/commit",
        aliases: &[],
        forms: &[form(
            "[instructions]",
            "Draft and approve a commit from staged changes",
        )],
    },
    Command {
        name: "/add-dir",
        aliases: &["/dirs"],
        forms: &[form("[path]", "List or add extra workspace directories")],
    },
    Command {
        name: "/hotkeys",
        aliases: &[],
        forms: &[form("", "Show active composer keybindings")],
    },
    Command {
        name: "/new",
        aliases: &[],
        forms: &[form("[name]", "Start a fresh session, optionally named")],
    },
    Command {
        name: "/name",
        aliases: &[],
        forms: &[form(
            "[name|--suggest]",
            "Show, set or suggest the session display name",
        )],
    },
    Command {
        name: "/session",
        aliases: &[],
        forms: &[form(
            "[pick]",
            "Show session details or open the session picker",
        )],
    },
    Command {
        name: "/tree",
        aliases: &[],
        forms: &[form(
            "[node-prefix] [--restore-files] [--summarize]",
            "Inspect or switch branches, optionally restoring file checkpoints",
        )],
    },
    Command {
        name: "/diff",
        aliases: &[],
        forms: &[
            form(
                "[worktree|turns|<N|id|last>|undo|checkpoints] [--full]",
                "Inspect working-tree and per-turn diffs",
            ),
            form("staged", "Inspect the staged snapshot"),
            form(
                "review [worktree|branch REF|turn N|staged] [--commit] [-- focus]",
                "Review a diff read-only",
            ),
        ],
    },
    Command {
        name: "/undo",
        aliases: &["/checkpoints"],
        forms: &[form(
            "[list]",
            "Revert the last turn's file edits or list checkpoints",
        )],
    },
    Command {
        name: "/clone",
        aliases: &[],
        forms: &[form("", "Duplicate the active branch into a new session")],
    },
    Command {
        name: "/fork",
        aliases: &[],
        forms: &[form(
            "[number|node-prefix]",
            "Fork a new session from an earlier user message",
        )],
    },
    Command {
        name: "/import",
        aliases: &[],
        forms: &[form(
            "<path>",
            "Import a JSONL session file and switch to it",
        )],
    },
    Command {
        name: "/resume",
        aliases: &[],
        forms: &[form(
            "[id|number|name]",
            "Open the session picker or resume by selector",
        )],
    },
    Command {
        name: "/copy",
        aliases: &[],
        forms: &[form(
            "",
            "Copy the last assistant answer (OSC 52, also Ctrl+X)",
        )],
    },
    Command {
        name: "/export",
        aliases: &[],
        forms: &[form(
            "[path|html|jsonl]",
            "Export the session to HTML or JSONL",
        )],
    },
    Command {
        name: "/debug",
        aliases: &[],
        forms: &[form(
            "[path]",
            "Write rendered output and messages to a debug log",
        )],
    },
    Command {
        name: "/skills",
        aliases: &[],
        forms: &[form("", "List discovered skills and prompt templates")],
    },
    Command {
        name: "/learn",
        aliases: &[],
        forms: &[
            form("<file|folder|url>", "Learn a skill from a local source or URL (trusted project)"),
            form("--lesson <name>", "Review a project comparison and preview its proposed skill"),
        ],
    },
    Command {
        name: "/agents",
        aliases: &[],
        forms: &[form(
            "[name] [prompt]",
            "List agent profiles or run a sub-agent turn",
        )],
    },
    Command {
        name: "/import-config",
        aliases: &[],
        forms: &[form(
            "<claude|codex>",
            "Preview and import trusted MCP servers and hooks",
        )],
    },
    Command {
        name: "/mcp",
        aliases: &[],
        forms: &[form(
            "[list|tools|reconnect|enable|disable]",
            "Inspect or manage MCP servers and tools",
        )],
    },
    Command {
        name: "/lsp",
        aliases: &[],
        forms: &[form("", "Show language-server availability (needs --lsp)")],
    },
    Command {
        name: "/arena",
        aliases: &[],
        forms: &[
            form(
                "--models A,B [--verify cmd] -- task",
                "Run models one after another in linked worktrees",
            ),
            form(
                "merge N",
                "Fast-forward the chosen candidate into the checkout",
            ),
        ],
    },
    Command {
        name: "/compact",
        aliases: &[],
        forms: &[form(
            "[instructions|prune]",
            "Summarize older context, or prune stale tool output",
        )],
    },
    Command {
        name: "/clear",
        aliases: &[],
        forms: &[form(
            "",
            "Reset the active branch to the root system prompt",
        )],
    },
    Command {
        name: "/help",
        aliases: &[],
        forms: &[form("", "Show commands and input shortcuts")],
    },
    Command {
        name: "/quit",
        aliases: &["/exit", "/q"],
        forms: &[form("", "Exit and print the session summary")],
    },
];

/// Input that is not a command, listed after the commands in `/help`.
const INPUT_NOTES: &[(&str, &str)] = &[
    (
        "!cmd / !!cmd",
        "Run a shell command; !cmd adds its output to the conversation, !!cmd keeps it local",
    ),
    (
        "@path / @fuzzy",
        "Attach a file inline (Tab completes paths and @fuzzy names)",
    ),
    (
        "/skill:<name> [args]",
        "Run a skill; /prompt:<name> runs a prompt template, /<name> either",
    ),
];

/// Width of the usage column in `/help`.
const USAGE_WIDTH: usize = 45;

/// Looks up a built-in command by its name or an alias, with the leading slash.
pub fn find(name: &str) -> Option<&'static Command> {
    COMMANDS
        .iter()
        .find(|c| c.name == name || c.aliases.contains(&name))
}

/// The `/help` lines after its heading, without colour.
pub fn help_lines() -> Vec<String> {
    let mut lines = Vec::new();
    for command in COMMANDS {
        for form in command.forms {
            let usage = if form.args.is_empty() {
                command.name.to_string()
            } else {
                format!("{} {}", command.name, form.args)
            };
            lines.push(help_line(&usage, form.help));
        }
    }
    for (usage, help) in INPUT_NOTES {
        lines.push(help_line(usage, help));
    }
    lines
}

fn help_line(usage: &str, help: &str) -> String {
    if usage.chars().count() < USAGE_WIDTH {
        format!("  {usage:<USAGE_WIDTH$}{help}")
    } else {
        format!("  {usage}\n  {:<USAGE_WIDTH$}{help}", "")
    }
}

/// The names the composer completes after `/`, each with one line of help: the built-in
/// commands, then each skill as `/skill:<name>` and each prompt template as `/prompt:<name>`,
/// plus the short `/<name>` form wherever that name reaches the resource, as
/// `ResourcePack::expand_slash_prompt` resolves it after the built-ins. Names carry the leading
/// slash and no arguments. Aliases are left out so each command shows once.
pub fn completion_entries(resources: &ResourcePack) -> Vec<(String, String)> {
    let mut entries: Vec<(String, String)> = COMMANDS
        .iter()
        .map(|c| (c.name.to_string(), c.forms[0].help.to_string()))
        .collect();
    let mut short = Vec::new();
    for (name, skill) in &resources.skills {
        let help = one_line(&skill.description, "Skill");
        entries.push((format!("/skill:{name}"), help.clone()));
        if find(&format!("/{name}")).is_none() {
            short.push((format!("/{name}"), help));
        }
    }
    for (name, prompt) in &resources.prompts {
        let help = one_line(&prompt.description, "Prompt template");
        entries.push((format!("/prompt:{name}"), help.clone()));
        if find(&format!("/{name}")).is_none() && !resources.skills.contains_key(name) {
            short.push((format!("/{name}"), help));
        }
    }
    entries.extend(short);
    entries
}

/// The first line of a description, with control characters dropped, or `fallback` when it is
/// empty.
fn one_line(description: &str, fallback: &str) -> String {
    let line: String = description
        .lines()
        .map(str::trim)
        .find(|l| !l.is_empty())
        .unwrap_or("")
        .chars()
        .filter(|c| !c.is_control())
        .collect();
    if line.is_empty() {
        fallback.to_string()
    } else {
        line
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::skills::{PromptTemplate, Skill};
    use std::collections::BTreeSet;
    use std::path::PathBuf;

    /// The command names `handle_slash_command` matches, read from its source.
    fn dispatched_names() -> BTreeSet<String> {
        let source = include_str!("agent.rs");
        let start = source
            .find("async fn handle_slash_command(")
            .expect("handle_slash_command is in agent.rs");
        let body = &source[start..];
        let end = body.find("\n    }\n").expect("the function ends");
        let mut names = BTreeSet::new();
        for line in body[..end].lines() {
            let trimmed = line.trim_start();
            // The arms of the top-level `match head`, indented twelve spaces.
            if line.len() - trimmed.len() != 12 || !trimmed.starts_with("\"/") {
                continue;
            }
            let Some((pattern, _)) = trimmed.split_once("=>") else {
                continue;
            };
            for name in pattern.split('|') {
                names.insert(name.trim().trim_matches('"').to_string());
            }
        }
        names
    }

    #[test]
    fn the_table_matches_the_dispatched_commands() {
        let dispatched = dispatched_names();
        assert!(dispatched.len() > 40, "read too few arms: {dispatched:?}");
        let mut listed = BTreeSet::new();
        for command in COMMANDS {
            assert!(!command.forms.is_empty(), "{} has no usage", command.name);
            listed.insert(command.name.to_string());
            for alias in command.aliases {
                listed.insert(alias.to_string());
            }
        }
        assert_eq!(
            listed, dispatched,
            "commands.rs and handle_slash_command disagree"
        );
    }

    #[test]
    fn names_are_unique_and_slashed() {
        let mut seen = BTreeSet::new();
        for command in COMMANDS {
            for name in std::iter::once(&command.name).chain(command.aliases) {
                assert!(
                    name.starts_with('/') && !name.contains(char::is_whitespace),
                    "{name}"
                );
                assert!(seen.insert(*name), "{name} is listed twice");
            }
        }
    }

    #[test]
    fn help_lists_every_form_and_keeps_long_usage_readable() {
        let lines = help_lines();
        let forms: usize = COMMANDS.iter().map(|c| c.forms.len()).sum();
        assert_eq!(lines.len(), forms + INPUT_NOTES.len());
        assert!(lines.iter().any(
            |l| l.starts_with("  /quit ") && l.ends_with("Exit and print the session summary")
        ));
        let plan_goal = lines
            .iter()
            .find(|l| l.contains("/plan approve [mode] --goal"))
            .expect("a long usage line");
        assert!(
            plan_goal.contains("\n  "),
            "a usage wider than the column wraps: {plan_goal}"
        );
        for line in &lines {
            assert!(!line.contains('\u{2014}'), "no em dash in help: {line}");
        }
    }

    fn pack(skills: &[(&str, &str)], prompts: &[(&str, &str)]) -> ResourcePack {
        let mut pack = ResourcePack::default();
        for (name, description) in skills {
            pack.skills.insert(
                name.to_string(),
                Skill {
                    name: name.to_string(),
                    description: description.to_string(),
                    body: String::new(),
                    path: PathBuf::new(),
                },
            );
        }
        for (name, description) in prompts {
            pack.prompts.insert(
                name.to_string(),
                PromptTemplate {
                    name: name.to_string(),
                    description: description.to_string(),
                    body: String::new(),
                    path: PathBuf::new(),
                },
            );
        }
        pack
    }

    #[test]
    fn completion_lists_builtins_then_resources_with_reachable_short_names() {
        let resources = pack(
            &[
                ("deploy", "Ship the build\nmore text"),
                ("review", "Shadowed by /review"),
                ("both", ""),
            ],
            &[
                ("fix", "Fix a bug"),
                ("both", "Template shadowed by the skill"),
                ("help", "x"),
            ],
        );
        let entries = completion_entries(&resources);
        let names: Vec<&str> = entries.iter().map(|(n, _)| n.as_str()).collect();
        assert_eq!(names[0], "/stats");
        assert_eq!(
            &names[..COMMANDS.len()],
            COMMANDS
                .iter()
                .map(|c| c.name)
                .collect::<Vec<_>>()
                .as_slice()
        );
        assert!(
            !names.contains(&"/ctx") && !names.contains(&"/exit"),
            "aliases stay out"
        );
        let help = |name: &str| {
            entries
                .iter()
                .find(|(n, _)| n == name)
                .map(|(_, h)| h.as_str())
        };
        assert_eq!(help("/skill:deploy"), Some("Ship the build"));
        assert_eq!(help("/deploy"), Some("Ship the build"));
        assert_eq!(help("/skill:both"), Some("Skill"));
        assert_eq!(
            help("/both"),
            Some("Skill"),
            "a skill wins the short name over a template"
        );
        assert_eq!(help("/prompt:both"), Some("Template shadowed by the skill"));
        assert_eq!(help("/prompt:fix"), Some("Fix a bug"));
        assert_eq!(help("/fix"), Some("Fix a bug"));
        assert_eq!(help("/skill:review"), Some("Shadowed by /review"));
        assert_eq!(
            names.iter().filter(|n| **n == "/review").count(),
            1,
            "the built-in keeps /review"
        );
        assert_eq!(
            names.iter().filter(|n| **n == "/help").count(),
            1,
            "the built-in keeps /help"
        );
        for (name, help) in &entries {
            assert!(
                name.starts_with('/') && !name.contains(char::is_whitespace),
                "{name}"
            );
            assert!(!help.contains('\n'), "{name}: {help:?}");
        }
    }

    #[test]
    fn descriptions_lose_control_characters() {
        let resources = pack(&[("x", "\n  \x1b[31mred\x07 line\n")], &[]);
        let entries = completion_entries(&resources);
        let help = entries.iter().find(|(n, _)| n == "/skill:x").unwrap();
        assert_eq!(help.1, "[31mred line");
    }
}
