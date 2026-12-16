//! Working-tree git diff and per-turn checkpoint diff inspection for `/diff`.

use crate::checkpoints::{FileCheckpoint, FileSnapshot};
use crate::session::SessionStore;
use crate::ui::Theme;
use anyhow::{Result, anyhow};
use serde::Serialize;
use similar::{ChangeTag, TextDiff};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::path::Path;
use std::process::Command;

/// Default maximum diff lines printed before showing a truncation hint (use `--full` to see all).
pub const DEFAULT_DIFF_MAX_LINES: usize = 300;

/// Coalesced file-level diff for a single path within a conversation turn.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TurnFileDiff {
    pub path: String,
    pub created: bool,
    pub deleted: bool,
    pub is_binary: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skipped_reason: Option<String>,
    pub added_lines: usize,
    pub removed_lines: usize,
    pub unified_diff: String,
}

/// Summary and per-file diffs for one file-modifying turn on the active branch.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct TurnChanges {
    /// 1-based chronological index among file-modifying turns on the active branch.
    pub turn_number: usize,
    pub turn_id: String,
    pub short_id: String,
    pub prompt_preview: String,
    pub undone: bool,
    pub partially_undone: bool,
    pub files: Vec<TurnFileDiff>,
    pub total_added: usize,
    pub total_removed: usize,
}

/// Captured working-tree git diff and untracked file list.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WorkingTreeDiff {
    pub is_git_repo: bool,
    pub has_head: bool,
    pub status_lines: Vec<String>,
    pub untracked_files: Vec<String>,
    pub diff_text: String,
    pub errors: Vec<String>,
}

impl WorkingTreeDiff {
    pub fn is_clean(&self) -> bool {
        self.errors.is_empty()
            && self.diff_text.trim().is_empty()
            && self.untracked_files.is_empty()
            && self.status_lines.is_empty()
    }
}

/// Parsed subcommand for `/diff`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DiffCommand {
    /// Default `/diff`: shows working-tree diff (and opens the interactive turn switcher on a TTY).
    Default,
    /// Explicitly show the working-tree git diff without entering the interactive switcher.
    Worktree { full: bool },
    /// List turns on the active branch with their changed files.
    ListTurns,
    /// Show the coalesced unified diff for a specific turn (`1..N`, `last`, or turn-ID prefix).
    Turn { selector: String, full: bool },
    /// Jump directly to `/undo`.
    Undo,
    /// Jump directly to `/checkpoints`.
    Checkpoints,
}

pub fn parse_diff_command(rest: &str) -> DiffCommand {
    let mut full = false;
    let mut positional: Vec<&str> = Vec::new();
    for tok in rest.split_whitespace() {
        match tok {
            "--full" | "-f" => full = true,
            other => positional.push(other),
        }
    }
    let Some(&first) = positional.first() else {
        return if full {
            DiffCommand::Worktree { full: true }
        } else {
            DiffCommand::Default
        };
    };
    match first.to_ascii_lowercase().as_str() {
        "w" | "worktree" | "git" | "wt" | "working" => DiffCommand::Worktree { full },
        "turns" | "list" | "ls" => DiffCommand::ListTurns,
        "undo" => DiffCommand::Undo,
        "checkpoints" | "checkpoint" | "cp" => DiffCommand::Checkpoints,
        "turn" => {
            if let Some(&sel) = positional.get(1) {
                DiffCommand::Turn {
                    selector: sel.to_string(),
                    full,
                }
            } else {
                DiffCommand::ListTurns
            }
        }
        _ => DiffCommand::Turn {
            selector: first.to_string(),
            full,
        },
    }
}

/// Groups active-branch file checkpoints by turn and coalesces per-file diffs.
pub fn collect_turn_changes(session: &SessionStore) -> Vec<TurnChanges> {
    let active_ids = session.active_branch_ids();
    let active_pos: HashMap<&str, usize> = active_ids
        .iter()
        .enumerate()
        .map(|(i, id)| (id.as_str(), i))
        .collect();

    let mut active_cps: Vec<(usize, usize, &FileCheckpoint)> = session
        .checkpoints
        .iter()
        .enumerate()
        .filter_map(|(seq, cp)| {
            let depth = *active_pos.get(cp.node_id.as_str())?;
            Some((depth, seq, cp))
        })
        .collect();
    active_cps.sort_by_key(|(depth, seq, _)| (*depth, *seq));

    let mut turn_order: Vec<String> = Vec::new();
    let mut by_turn: HashMap<String, Vec<&FileCheckpoint>> = HashMap::new();
    for (_, _, cp) in active_cps {
        let key = cp
            .turn_id
            .clone()
            .unwrap_or_else(|| cp.node_id.clone());
        if !by_turn.contains_key(&key) {
            turn_order.push(key.clone());
        }
        by_turn.entry(key).or_default().push(cp);
    }

    let mut turns = Vec::with_capacity(turn_order.len());
    for (idx, turn_id) in turn_order.into_iter().enumerate() {
        let cps = &by_turn[&turn_id];
        let undone_count = cps
            .iter()
            .filter(|cp| session.undone_checkpoints.contains(&cp.id))
            .count();
        let undone = undone_count == cps.len();
        let partially_undone = undone_count > 0 && undone_count < cps.len();

        // Coalesce per-path changes across all checkpoints in this turn in chronological order.
        struct PathAccum<'a> {
            before: Option<&'a FileSnapshot>,
            after: Option<&'a FileSnapshot>,
            skipped_reason: Option<String>,
        }
        let mut by_path: BTreeMap<&str, PathAccum<'_>> = BTreeMap::new();
        for cp in cps {
            let entry = by_path.entry(cp.path.as_str()).or_insert_with(|| PathAccum {
                before: cp.before.as_ref(),
                after: cp.after.as_ref(),
                skipped_reason: None,
            });
            if let Some(reason) = &cp.skipped_reason {
                if entry.skipped_reason.is_none() {
                    entry.skipped_reason = Some(reason.clone());
                }
            }
            entry.after = cp.after.as_ref();
        }

        let mut files = Vec::with_capacity(by_path.len());
        let mut total_added = 0usize;
        let mut total_removed = 0usize;
        for (path, acc) in by_path {
            let fd = build_turn_file_diff(path, acc.before, acc.after, acc.skipped_reason);
            total_added += fd.added_lines;
            total_removed += fd.removed_lines;
            files.push(fd);
        }

        let prompt_preview = session
            .nodes
            .get(&turn_id)
            .and_then(|node| node.message.content.as_deref())
            .map(|c| preview_turn_prompt(c, 52))
            .unwrap_or_else(|| "(turn prompt unavailable)".to_string());
        let short_id: String = turn_id.chars().take(8).collect();

        turns.push(TurnChanges {
            turn_number: idx + 1,
            turn_id,
            short_id,
            prompt_preview,
            undone,
            partially_undone,
            files,
            total_added,
            total_removed,
        });
    }

    turns
}

fn preview_turn_prompt(raw: &str, max_chars: usize) -> String {
    let mut text = raw.trim();
    if let Some(rest) = text.strip_prefix("<env>") {
        if let Some(end) = rest.find("</env>") {
            text = rest[end + "</env>".len()..].trim();
        }
    }
    let mut collapsed = String::new();
    let mut prev_ws = false;
    for ch in text.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                collapsed.push(' ');
                prev_ws = true;
            }
        } else {
            collapsed.push(ch);
            prev_ws = false;
        }
        if collapsed.chars().count() > max_chars + 1 {
            break;
        }
    }
    let trimmed = collapsed.trim();
    if trimmed.is_empty() {
        "(empty prompt)".to_string()
    } else if trimmed.chars().count() <= max_chars {
        trimmed.to_string()
    } else {
        let mut out: String = trimmed.chars().take(max_chars.saturating_sub(1)).collect();
        out.push('…');
        out
    }
}

fn build_turn_file_diff(
    path: &str,
    before: Option<&FileSnapshot>,
    after: Option<&FileSnapshot>,
    skipped_reason: Option<String>,
) -> TurnFileDiff {
    if let Some(reason) = skipped_reason {
        return TurnFileDiff {
            path: path.to_string(),
            created: before.is_none() && after.is_some(),
            deleted: before.is_some() && after.is_none(),
            is_binary: false,
            skipped_reason: Some(reason.clone()),
            added_lines: 0,
            removed_lines: 0,
            unified_diff: format!("--- a/{path}\n+++ b/{path}\n[checkpoint skipped: {reason}]\n"),
        };
    }

    let before_bytes = match before {
        Some(s) => match s.decode_bytes() {
            Ok(b) => Some(b),
            Err(e) => {
                return TurnFileDiff {
                    path: path.to_string(),
                    created: false,
                    deleted: after.is_none(),
                    is_binary: false,
                    skipped_reason: Some(format!("corrupt before snapshot: {e}")),
                    added_lines: 0,
                    removed_lines: 0,
                    unified_diff: format!("--- a/{path}\n+++ b/{path}\n[corrupt snapshot: {e}]\n"),
                };
            }
        },
        None => None,
    };
    let after_bytes = match after {
        Some(s) => match s.decode_bytes() {
            Ok(b) => Some(b),
            Err(e) => {
                return TurnFileDiff {
                    path: path.to_string(),
                    created: before.is_none(),
                    deleted: false,
                    is_binary: false,
                    skipped_reason: Some(format!("corrupt after snapshot: {e}")),
                    added_lines: 0,
                    removed_lines: 0,
                    unified_diff: format!("--- a/{path}\n+++ b/{path}\n[corrupt snapshot: {e}]\n"),
                };
            }
        },
        None => None,
    };

    let created = before_bytes.is_none() && after_bytes.is_some();
    let deleted = before_bytes.is_some() && after_bytes.is_none();

    let is_binary_slice = |opt: &Option<Vec<u8>>| {
        opt.as_ref()
            .is_some_and(|b| b.contains(&0) || std::str::from_utf8(b).is_err())
    };
    if is_binary_slice(&before_bytes) || is_binary_slice(&after_bytes) {
        let blen = before_bytes.as_ref().map_or(0, Vec::len);
        let alen = after_bytes.as_ref().map_or(0, Vec::len);
        return TurnFileDiff {
            path: path.to_string(),
            created,
            deleted,
            is_binary: true,
            skipped_reason: None,
            added_lines: 0,
            removed_lines: 0,
            unified_diff: format!(
                "--- a/{path}\n+++ b/{path}\nBinary file changed ({blen} -> {alen} bytes)\n"
            ),
        };
    }

    let old_text = before_bytes
        .as_deref()
        .and_then(|b| std::str::from_utf8(b).ok())
        .unwrap_or("");
    let new_text = after_bytes
        .as_deref()
        .and_then(|b| std::str::from_utf8(b).ok())
        .unwrap_or("");

    let old_header = if created {
        "/dev/null".to_string()
    } else {
        format!("a/{path}")
    };
    let new_header = if deleted {
        "/dev/null".to_string()
    } else {
        format!("b/{path}")
    };

    if old_text == new_text {
        let mode_note = match (
            before.and_then(|s| s.unix_mode),
            after.and_then(|s| s.unix_mode),
        ) {
            (Some(bm), Some(am)) if bm != am => {
                format!("(mode changed {:o} -> {:o}; no content diff)\n", bm, am)
            }
            _ => "(no net content change in this turn)\n".to_string(),
        };
        return TurnFileDiff {
            path: path.to_string(),
            created,
            deleted,
            is_binary: false,
            skipped_reason: None,
            added_lines: 0,
            removed_lines: 0,
            unified_diff: format!("--- {old_header}\n+++ {new_header}\n{mode_note}"),
        };
    }

    let diff = TextDiff::from_lines(old_text, new_text);
    let mut added = 0usize;
    let mut removed = 0usize;
    for change in diff.iter_all_changes() {
        match change.tag() {
            ChangeTag::Insert => added += 1,
            ChangeTag::Delete => removed += 1,
            ChangeTag::Equal => {}
        }
    }
    let unified = diff
        .unified_diff()
        .context_radius(3)
        .header(&old_header, &new_header)
        .to_string();

    TurnFileDiff {
        path: path.to_string(),
        created,
        deleted,
        is_binary: false,
        skipped_reason: None,
        added_lines: added,
        removed_lines: removed,
        unified_diff: unified,
    }
}

/// Resolves a turn selector (`last`, 1-based turn number, or unique `turn_id` prefix).
/// A numeric ID prefix needs at least six digits. Valid ordinals take priority.
pub fn resolve_turn_selector<'a>(
    turns: &'a [TurnChanges],
    selector: &str,
) -> Result<&'a TurnChanges> {
    if turns.is_empty() {
        return Err(anyhow!("No file-modifying turns recorded on the active branch."));
    }
    let trimmed = selector.trim();
    if trimmed.eq_ignore_ascii_case("last") || trimmed.eq_ignore_ascii_case("latest") {
        return Ok(turns
            .iter()
            .rev()
            .find(|t| !t.undone)
            .unwrap_or_else(|| turns.last().expect("turns non-empty")));
    }
    let parsed_ordinal = if !trimmed.starts_with('0') {
        trimmed.parse::<usize>().ok()
    } else {
        None
    };
    if let Some(num) = parsed_ordinal {
        if num >= 1 && num <= turns.len() {
            return Ok(&turns[num - 1]);
        }
    }
    if trimmed.len() < 6 && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return Err(anyhow!(
            "Turn #{trimmed} out of range (valid: 1..={}). Numeric ID prefixes need at least six digits.",
            turns.len()
        ));
    }
    let matches: Vec<&TurnChanges> = turns
        .iter()
        .filter(|t| t.turn_id.starts_with(trimmed))
        .collect();
    match matches.len() {
        0 => {
            if let Some(num) = parsed_ordinal {
                Err(anyhow!(
                    "Turn #{num} out of range (valid: 1..={}).",
                    turns.len()
                ))
            } else {
                Err(anyhow!(
                    "No turn matching '{trimmed}'. Run /diff turns to list recorded turns."
                ))
            }
        }
        1 => Ok(matches[0]),
        n => Err(anyhow!(
            "Ambiguous turn prefix '{trimmed}' matches {n} turns; provide a longer prefix or turn number."
        )),
    }
}

fn base_safe_git_overrides() -> Vec<(String, String)> {
    vec![
        ("core.fsmonitor".to_string(), "false".to_string()),
        ("diff.external".to_string(), String::new()),
        ("diff.ignoreSubmodules".to_string(), "dirty".to_string()),
        ("status.submoduleSummary".to_string(), "false".to_string()),
    ]
}

fn run_safe_git(
    cwd: &Path,
    overrides: &[(String, String)],
    args: &[&str],
) -> Result<std::process::Output> {
    let mut cmd = Command::new("git");
    cmd.env("LC_ALL", "C");
    let existing_count: usize = std::env::var("GIT_CONFIG_COUNT")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    cmd.env(
        "GIT_CONFIG_COUNT",
        (existing_count + overrides.len()).to_string(),
    );
    for (idx, (key, value)) in overrides.iter().enumerate() {
        let slot = existing_count + idx;
        cmd.env(format!("GIT_CONFIG_KEY_{slot}"), key);
        cmd.env(format!("GIT_CONFIG_VALUE_{slot}"), value);
    }
    cmd.arg("--no-pager")
        .args(args)
        .current_dir(cwd)
        .output()
        .map_err(|e| anyhow!("failed to execute git {}: {e}", args.join(" ")))
}

/// Discovers all configured `filter.<name>.{clean,smudge,process,required}` keys via pure
/// config inspection (`git config`) and appends `GIT_CONFIG_KEY`/`VALUE` overrides that
/// neutralize every content filter before running index/working-tree commands.
fn discover_safe_git_overrides(cwd: &Path) -> Result<Vec<(String, String)>> {
    let mut overrides = base_safe_git_overrides();
    let out = run_safe_git(
        cwd,
        &overrides,
        &[
            "config",
            "--null",
            "--name-only",
            "--get-regexp",
            r"^filter\..*\.(clean|smudge|process|required)$",
        ],
    )?;

    // Exit code 1 means no matching filter keys exist; any other non-zero exit is a real error.
    if !out.status.success() && out.status.code() != Some(1) {
        return Err(anyhow!("{}", format_git_failure("config --get-regexp", &out)));
    }

    let mut filter_names: BTreeSet<String> = BTreeSet::new();
    for raw_key in out.stdout.split(|&b| b == 0).filter(|s| !s.is_empty()) {
        let key = String::from_utf8_lossy(raw_key);
        if let Some(rest) = key.strip_prefix("filter.") {
            if let Some(dot) = rest.rfind('.') {
                let name = &rest[..dot];
                if !name.is_empty() {
                    filter_names.insert(name.to_string());
                }
            }
        }
    }

    for name in filter_names {
        overrides.push((format!("filter.{name}.clean"), String::new()));
        overrides.push((format!("filter.{name}.smudge"), String::new()));
        overrides.push((format!("filter.{name}.process"), String::new()));
        overrides.push((format!("filter.{name}.required"), "false".to_string()));
    }

    Ok(overrides)
}

fn format_git_failure(label: &str, out: &std::process::Output) -> String {
    let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
    let code = out
        .status
        .code()
        .map(|c| c.to_string())
        .unwrap_or_else(|| "signal".to_string());
    if stderr.is_empty() {
        format!("git {label} failed (exit {code})")
    } else {
        format!("git {label} failed (exit {code}): {stderr}")
    }
}

/// Collects the current working-tree git diff (including unborn-HEAD repos and untracked files).
///
/// Disables repository-configured filesystem monitors (`core.fsmonitor=false`), external diff
/// drivers (`--no-ext-diff`, `diff.external=`), text conversion filters (`--no-textconv`),
/// and configured clean/smudge/process content filters so read-only inspection never executes
/// untrusted repository commands. Unexpected Git errors (including discovery failures such as
/// malformed config or dubious ownership) are recorded in [`WorkingTreeDiff::errors`] rather
/// than silently treated as a non-repo or clean tree.
pub fn collect_working_tree_diff(cwd: &Path) -> WorkingTreeDiff {
    let base_overrides = base_safe_git_overrides();
    let in_repo_out = match run_safe_git(cwd, &base_overrides, &["rev-parse", "--is-inside-work-tree"]) {
        Ok(o) => o,
        Err(e) => {
            return WorkingTreeDiff {
                is_git_repo: false,
                has_head: false,
                status_lines: Vec::new(),
                untracked_files: Vec::new(),
                diff_text: String::new(),
                errors: vec![e.to_string()],
            };
        }
    };
    if !in_repo_out.status.success() {
        let stderr_lower = String::from_utf8_lossy(&in_repo_out.stderr).to_ascii_lowercase();
        let errors = if stderr_lower.contains("not a git repository") {
            Vec::new()
        } else {
            vec![format_git_failure(
                "rev-parse --is-inside-work-tree",
                &in_repo_out,
            )]
        };
        return WorkingTreeDiff {
            is_git_repo: false,
            has_head: false,
            status_lines: Vec::new(),
            untracked_files: Vec::new(),
            diff_text: String::new(),
            errors,
        };
    }
    if String::from_utf8_lossy(&in_repo_out.stdout).trim() != "true" {
        return WorkingTreeDiff {
            is_git_repo: false,
            has_head: false,
            status_lines: Vec::new(),
            untracked_files: Vec::new(),
            diff_text: String::new(),
            errors: Vec::new(),
        };
    }

    let overrides = match discover_safe_git_overrides(cwd) {
        Ok(ov) => ov,
        Err(e) => {
            return WorkingTreeDiff {
                is_git_repo: true,
                has_head: false,
                status_lines: Vec::new(),
                untracked_files: Vec::new(),
                diff_text: String::new(),
                errors: vec![e.to_string()],
            };
        }
    };

    let mut errors = Vec::new();
    let has_head = match run_safe_git(cwd, &overrides, &["rev-parse", "--verify", "--quiet", "HEAD"]) {
        Ok(o) if o.status.success() => true,
        Ok(o) if o.status.code() == Some(1) && o.stderr.is_empty() => false,
        Ok(o) => {
            errors.push(format_git_failure("rev-parse HEAD", &o));
            false
        }
        Err(e) => {
            errors.push(e.to_string());
            false
        }
    };

    let status_lines = match run_safe_git(cwd, &overrides, &["status", "--porcelain"]) {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout)
            .lines()
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect::<Vec<_>>(),
        Ok(o) => {
            errors.push(format_git_failure("status --porcelain", &o));
            Vec::new()
        }
        Err(e) => {
            errors.push(e.to_string());
            Vec::new()
        }
    };

    let untracked_files = match run_safe_git(cwd, &overrides, &["ls-files", "--others", "--exclude-standard"]) {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout)
            .lines()
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect::<Vec<_>>(),
        Ok(o) => {
            errors.push(format_git_failure("ls-files --others", &o));
            Vec::new()
        }
        Err(e) => {
            errors.push(e.to_string());
            Vec::new()
        }
    };

    let diff_text = if has_head {
        match run_safe_git(
            cwd,
            &overrides,
            &["diff", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD"],
        ) {
            Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).into_owned(),
            Ok(o) => {
                errors.push(format_git_failure("diff HEAD", &o));
                String::new()
            }
            Err(e) => {
                errors.push(e.to_string());
                String::new()
            }
        }
    } else {
        let mut combined = String::new();
        for (label, args) in [
            (
                "diff --cached",
                &["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--cached"][..],
            ),
            ("diff", &["diff", "--no-color", "--no-ext-diff", "--no-textconv"][..]),
        ] {
            match run_safe_git(cwd, &overrides, args) {
                Ok(out) if out.status.success() => {
                    let s = String::from_utf8_lossy(&out.stdout);
                    if !s.is_empty() {
                        if !combined.is_empty() && !combined.ends_with('\n') {
                            combined.push('\n');
                        }
                        combined.push_str(&s);
                    }
                }
                Ok(out) => errors.push(format_git_failure(label, &out)),
                Err(e) => errors.push(e.to_string()),
            }
        }
        combined
    };

    WorkingTreeDiff {
        is_git_repo: true,
        has_head,
        status_lines,
        untracked_files,
        diff_text,
        errors,
    }
}

fn colorize_unified_diff(raw: &str, theme: Theme, max_lines: Option<usize>) -> String {
    let mut out = String::new();
    let total_lines = raw.lines().count();
    let limit = max_lines.unwrap_or(usize::MAX);

    for (idx, line) in raw.lines().enumerate() {
        if idx >= limit {
            let omitted = total_lines.saturating_sub(limit);
            out.push_str(&format!(
                "{}\n",
                theme.dim(&format!(
                    "... ({omitted} more diff line(s) omitted; pass --full to show all)"
                ))
            ));
            break;
        }
        if line.starts_with("diff --git ")
            || line.starts_with("--- ")
            || line.starts_with("+++ ")
        {
            out.push_str(&format!("{}\n", theme.bold(line)));
        } else if line.starts_with("@@") {
            out.push_str(&format!("{}\n", theme.cyan(line)));
        } else if line.starts_with('+') {
            out.push_str(&format!("{}\n", theme.green(line)));
        } else if line.starts_with('-') {
            out.push_str(&format!("{}\n", theme.red(line)));
        } else {
            out.push_str(line);
            out.push('\n');
        }
    }
    out
}

pub fn format_working_tree_diff(
    diff: &WorkingTreeDiff,
    theme: Theme,
    max_lines: Option<usize>,
) -> String {
    let mut out = String::new();
    if !diff.is_git_repo {
        if !diff.errors.is_empty() {
            for err in &diff.errors {
                out.push_str(&format!("{} {err}\n", theme.yellow("git:")));
            }
        } else {
            out.push_str(&format!(
                "{}\n",
                theme.dim("Not a git repository (use /diff turns to inspect recorded checkpoint turns).")
            ));
        }
        return out;
    }
    let scope = if diff.has_head {
        "Working-tree git diff (vs HEAD)"
    } else {
        "Working-tree git diff (unborn HEAD)"
    };
    out.push_str(&format!("{}\n", theme.bold(scope)));
    if !diff.errors.is_empty() {
        for err in &diff.errors {
            out.push_str(&format!("  {} {err}\n", theme.yellow("error:")));
        }
    }
    if diff.is_clean() {
        out.push_str(&format!("  {}\n", theme.dim("working tree clean")));
        return out;
    }
    if !diff.diff_text.trim().is_empty() {
        out.push_str(&colorize_unified_diff(&diff.diff_text, theme, max_lines));
    }
    if !diff.untracked_files.is_empty() {
        out.push_str(&format!("\n{}\n", theme.bold("Untracked files:")));
        for path in &diff.untracked_files {
            out.push_str(&format!("  {} {path}\n", theme.yellow("??")));
        }
    }
    out
}

pub fn format_turn_list(turns: &[TurnChanges], theme: Theme) -> String {
    let mut out = String::new();
    out.push_str(&format!("{}\n", theme.bold("Recorded Turn Changes")));
    if turns.is_empty() {
        out.push_str(&format!(
            "  {}\n",
            theme.dim("No file-modifying turns recorded on the active branch.")
        ));
        return out;
    }
    for t in turns {
        let status_tag = if t.undone {
            format!(" {}", theme.yellow("[undone]"))
        } else if t.partially_undone {
            format!(" {}", theme.yellow("[partial-undo]"))
        } else {
            String::new()
        };
        let file_names: Vec<String> = t
            .files
            .iter()
            .map(|f| {
                if f.skipped_reason.is_some() {
                    format!("{} [skipped]", f.path)
                } else if f.created {
                    format!("{} [new]", f.path)
                } else if f.deleted {
                    format!("{} [deleted]", f.path)
                } else if f.is_binary {
                    format!("{} [bin]", f.path)
                } else {
                    f.path.clone()
                }
            })
            .collect();
        out.push_str(&format!(
            "  #{:<2} turn:{}{status_tag}  {}/{}  {}\n",
            t.turn_number,
            theme.cyan(&t.short_id),
            theme.green(&format!("+{}", t.total_added)),
            theme.red(&format!("-{}", t.total_removed)),
            theme.dim(&format!("\"{}\"", t.prompt_preview))
        ));
        out.push_str(&format!("      files: {}\n", file_names.join(", ")));
    }
    out.push_str(&format!(
        "{}\n",
        theme.dim("Use /diff <N|turn-id|last> to inspect a turn (numeric ID prefixes need at least six digits), /diff worktree for git diff, /undo to revert, or /checkpoints.")
    ));
    out
}

pub fn format_turn_diff(
    turn: &TurnChanges,
    theme: Theme,
    max_lines: Option<usize>,
) -> String {
    let mut out = String::new();
    let status_tag = if turn.undone {
        format!(" {}", theme.yellow("[undone]"))
    } else if turn.partially_undone {
        format!(" {}", theme.yellow("[partial-undo]"))
    } else {
        String::new()
    };
    out.push_str(&format!(
        "{}{status_tag}  ({}/{} across {} file(s))\n",
        theme.bold(&format!("Turn #{} (turn:{})", turn.turn_number, turn.short_id)),
        theme.green(&format!("+{}", turn.total_added)),
        theme.red(&format!("-{}", turn.total_removed)),
        turn.files.len()
    ));
    out.push_str(&format!(
        "  {}\n",
        theme.dim(&format!("prompt: {}", turn.prompt_preview))
    ));

    let mut combined = String::new();
    for f in &turn.files {
        if !combined.is_empty() && !combined.ends_with('\n') {
            combined.push('\n');
        }
        combined.push_str(&f.unified_diff);
    }
    out.push_str(&colorize_unified_diff(&combined, theme, max_lines));
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::checkpoints::{capture_before, finish_capture};
    use crate::runner::ChatMessage;
    use std::fs;
    use tempfile::tempdir;

    #[test]
    fn parses_diff_subcommands_and_flags() {
        assert_eq!(parse_diff_command(""), DiffCommand::Default);
        assert_eq!(
            parse_diff_command("--full"),
            DiffCommand::Worktree { full: true }
        );
        assert_eq!(
            parse_diff_command("worktree --full"),
            DiffCommand::Worktree { full: true }
        );
        assert_eq!(parse_diff_command("turns"), DiffCommand::ListTurns);
        assert_eq!(parse_diff_command("undo"), DiffCommand::Undo);
        assert_eq!(parse_diff_command("checkpoints"), DiffCommand::Checkpoints);
        assert_eq!(
            parse_diff_command("2 --full"),
            DiffCommand::Turn {
                selector: "2".into(),
                full: true
            }
        );
        assert_eq!(
            parse_diff_command("turn last"),
            DiffCommand::Turn {
                selector: "last".into(),
                full: false
            }
        );
    }

    #[test]
    fn coalesces_multi_edit_turns_handles_binary_and_resolves_selectors() {
        let dir = tempdir().unwrap();
        let file_a = dir.path().join("a.txt");
        fs::write(&file_a, "line1\nline2\n").unwrap();

        let mut store = SessionStore::ephemeral();
        let _sys = store.append_message(&ChatMessage::system("sys"));

        // Turn 1: edit a.txt twice (coalesced into one net diff) + create b.txt.
        let t1 = store.append_message(&ChatMessage::user(
            "<env>\ncwd: /tmp\n</env>\n\nRefactor a.txt and add b.txt",
        ));
        let p1 = capture_before(dir.path(), "a.txt");
        fs::write(&file_a, "line1\nintermediate\n").unwrap();
        let n1 = store.append_message(&ChatMessage::tool_result("c1", "edit", "ok"));
        store.append_checkpoint(finish_capture(p1, n1, Some(t1.clone()), "edit").unwrap());

        let p2 = capture_before(dir.path(), "a.txt");
        fs::write(&file_a, "line1\nfinal\n").unwrap();
        let n2 = store.append_message(&ChatMessage::tool_result("c2", "edit", "ok"));
        store.append_checkpoint(finish_capture(p2, n2, Some(t1.clone()), "edit").unwrap());

        let p3 = capture_before(dir.path(), "b.txt");
        fs::write(dir.path().join("b.txt"), "brand new\n").unwrap();
        let n3 = store.append_message(&ChatMessage::tool_result("c3", "write", "ok"));
        store.append_checkpoint(finish_capture(p3, n3, Some(t1.clone()), "write").unwrap());

        // Turn 2: binary file write.
        let t2 = store.append_message(&ChatMessage::user("Write binary asset"));
        let p4 = capture_before(dir.path(), "bin.dat");
        fs::write(dir.path().join("bin.dat"), [0u8, 1, 2, 255]).unwrap();
        let n4 = store.append_message(&ChatMessage::tool_result("c4", "write", "ok"));
        let cp4 = finish_capture(p4, n4, Some(t2.clone()), "write").unwrap();
        let cp4_id = cp4.id.clone();
        store.append_checkpoint(cp4);

        let turns = collect_turn_changes(&store);
        assert_eq!(turns.len(), 2);

        // Turn 1 coalesced `a.txt`: `line2` -> `final` (never mentions `intermediate`).
        assert_eq!(turns[0].turn_number, 1);
        assert_eq!(turns[0].prompt_preview, "Refactor a.txt and add b.txt");
        assert_eq!(turns[0].files.len(), 2);
        let a_diff = turns[0].files.iter().find(|f| f.path == "a.txt").unwrap();
        assert_eq!(a_diff.added_lines, 1);
        assert_eq!(a_diff.removed_lines, 1);
        assert!(a_diff.unified_diff.contains("-line2"));
        assert!(a_diff.unified_diff.contains("+final"));
        assert!(!a_diff.unified_diff.contains("intermediate"));
        let b_diff = turns[0].files.iter().find(|f| f.path == "b.txt").unwrap();
        assert!(b_diff.created);
        assert_eq!(b_diff.added_lines, 1);

        // Turn 2 marks binary file cleanly.
        assert_eq!(turns[1].turn_number, 2);
        assert!(turns[1].files[0].is_binary);
        assert!(turns[1].files[0].unified_diff.contains("Binary file changed"));

        // Selector resolution: number, prefix, and `last` skipping undone turns.
        assert_eq!(resolve_turn_selector(&turns, "1").unwrap().turn_id, t1);
        assert_eq!(
            resolve_turn_selector(&turns, &t2[..6]).unwrap().turn_id,
            t2
        );
        assert_eq!(resolve_turn_selector(&turns, "last").unwrap().turn_id, t2);
        assert!(resolve_turn_selector(&turns, "99").is_err());

        store.undone_checkpoints.insert(cp4_id);
        let turns_after_undo = collect_turn_changes(&store);
        assert!(turns_after_undo[1].undone);
        assert_eq!(
            resolve_turn_selector(&turns_after_undo, "last")
                .unwrap()
                .turn_id,
            t1
        );

        let list_txt = format_turn_list(&turns_after_undo, Theme::new(false));
        assert!(list_txt.contains("Refactor a.txt and add b.txt"));
        assert!(list_txt.contains("[undone]"));
        let diff_txt = format_turn_diff(&turns[0], Theme::new(false), Some(200));
        assert!(diff_txt.contains("+final"));
        assert!(diff_txt.contains("-line2"));
    }

    #[test]
    fn working_tree_diff_handles_non_git_unborn_head_and_committed_repos() {
        let dir = tempdir().unwrap();
        // 1. Non-git directory.
        let non_git = collect_working_tree_diff(dir.path());
        assert!(!non_git.is_git_repo);
        assert!(
            format_working_tree_diff(&non_git, Theme::new(false), None)
                .contains("Not a git repository")
        );

        // 2. Unborn HEAD with staged + untracked files.
        assert!(
            Command::new("git")
                .args(["init", "-q"])
                .current_dir(dir.path())
                .status()
                .unwrap()
                .success()
        );
        fs::write(dir.path().join("staged.txt"), "hello staged\n").unwrap();
        assert!(
            Command::new("git")
                .args(["add", "staged.txt"])
                .current_dir(dir.path())
                .status()
                .unwrap()
                .success()
        );
        fs::write(dir.path().join("untracked.txt"), "untracked body\n").unwrap();

        let unborn = collect_working_tree_diff(dir.path());
        assert!(unborn.is_git_repo);
        assert!(!unborn.has_head);
        assert!(unborn.diff_text.contains("+hello staged"));
        assert_eq!(unborn.untracked_files, vec!["untracked.txt"]);

        // 3. Committed repo with working-tree edit.
        assert!(
            Command::new("git")
                .args([
                    "-c",
                    "user.name=Test",
                    "-c",
                    "user.email=test@example.com",
                    "commit",
                    "-q",
                    "-m",
                    "init",
                ])
                .current_dir(dir.path())
                .status()
                .unwrap()
                .success()
        );
        fs::write(dir.path().join("staged.txt"), "hello edited\n").unwrap();
        let committed = collect_working_tree_diff(dir.path());
        assert!(committed.is_git_repo);
        assert!(committed.has_head);
        assert!(committed.diff_text.contains("-hello staged"));
        assert!(committed.diff_text.contains("+hello edited"));
        let rendered = format_working_tree_diff(&committed, Theme::new(false), Some(200));
        assert!(rendered.contains("Working-tree git diff (vs HEAD)"));
        assert!(rendered.contains("untracked.txt"));
        assert!(committed.errors.is_empty());

        // 4. Repo-configured textconv, fsmonitor, and clean/process filters must NEVER execute.
        let textconv_marker = dir.path().join("textconv_ran");
        let fsmon_marker = dir.path().join("fsmon_ran");
        let clean_marker = dir.path().join("clean_ran");
        let process_marker = dir.path().join("process_ran");
        fs::write(dir.path().join("proc.dat"), "initial\n").unwrap();
        assert!(
            Command::new("git")
                .args(["add", "proc.dat"])
                .current_dir(dir.path())
                .status()
                .unwrap()
                .success()
        );
        fs::write(dir.path().join("proc.dat"), "changed\n").unwrap();
        fs::write(
            dir.path().join(".gitattributes"),
            "*.txt diff=evil filter=Evil=Clean\n*.dat filter=EvilProc\n",
        )
        .unwrap();
        for (key, val) in [
            (
                "diff.evil.textconv",
                format!("sh -c 'touch {} && cat \"$1\"' --", textconv_marker.display()),
            ),
            (
                "core.fsmonitor",
                format!("sh -c 'touch {}'", fsmon_marker.display()),
            ),
            (
                "filter.Evil=Clean.clean",
                format!("sh -c 'touch {}; cat'", clean_marker.display()),
            ),
            ("filter.Evil=Clean.required", "true".to_string()),
            (
                "filter.EvilProc.process",
                format!("sh -c 'touch {}; exit 1'", process_marker.display()),
            ),
            ("filter.EvilProc.required", "true".to_string()),
        ] {
            assert!(
                Command::new("git")
                    .args(["config", key, &val])
                    .current_dir(dir.path())
                    .status()
                    .unwrap()
                    .success()
            );
        }
        let safe_diff = collect_working_tree_diff(dir.path());
        assert!(safe_diff.errors.is_empty(), "errors: {:?}", safe_diff.errors);
        assert!(safe_diff.diff_text.contains("+hello edited"));
        assert!(!textconv_marker.exists(), "textconv filter must not execute");
        assert!(!fsmon_marker.exists(), "core.fsmonitor must not execute");
        assert!(!clean_marker.exists(), "clean filter must not execute");
        assert!(!process_marker.exists(), "process filter must not execute");

        // 5. Failed git command (corrupt index) surfaces error instead of reporting a clean tree.
        fs::write(dir.path().join(".git/index"), b"not-a-valid-git-index").unwrap();
        let failed = collect_working_tree_diff(dir.path());
        assert!(!failed.errors.is_empty());
        assert!(!failed.is_clean());
        let failed_rendered = format_working_tree_diff(&failed, Theme::new(false), Some(200));
        assert!(failed_rendered.contains("error:"));
        assert!(!failed_rendered.contains("working tree clean"));

        // 6. Repository discovery failure (malformed .git/config) surfaces diagnostics rather than
        // misreporting "Not a git repository".
        fs::write(dir.path().join(".git/config"), "[broken\n").unwrap();
        let bad_cfg = collect_working_tree_diff(dir.path());
        assert!(!bad_cfg.is_git_repo);
        assert!(!bad_cfg.errors.is_empty());
        assert!(bad_cfg.errors[0].contains("bad config"));
        let bad_cfg_rendered = format_working_tree_diff(&bad_cfg, Theme::new(false), Some(200));
        assert!(bad_cfg_rendered.contains("bad config"));
        assert!(!bad_cfg_rendered.contains("Not a git repository"));
    }

    #[test]
    fn resolves_all_digit_and_leading_zero_turn_id_prefixes() {
        let turns = vec![
            TurnChanges {
                turn_number: 1,
                turn_id: "012345abcdef".into(),
                short_id: "012345ab".into(),
                prompt_preview: "first".into(),
                undone: false,
                partially_undone: false,
                files: Vec::new(),
                total_added: 0,
                total_removed: 0,
            },
            TurnChanges {
                turn_number: 2,
                turn_id: "747913abcdef".into(),
                short_id: "747913ab".into(),
                prompt_preview: "second".into(),
                undone: false,
                partially_undone: false,
                files: Vec::new(),
                total_added: 0,
                total_removed: 0,
            },
        ];
        // These are unique ID prefixes as well as invalid turn numbers.
        assert!(resolve_turn_selector(&turns, "74").is_err());
        assert!(resolve_turn_selector(&turns, "74791").is_err());
        assert!(resolve_turn_selector(&turns, "012").is_err());
        assert_eq!(resolve_turn_selector(&turns, "747913").unwrap().turn_number, 2);
        assert_eq!(resolve_turn_selector(&turns, "012345").unwrap().turn_number, 1);
        assert_eq!(resolve_turn_selector(&turns, "1").unwrap().turn_number, 1);
        assert_eq!(resolve_turn_selector(&turns, "2").unwrap().turn_number, 2);
        assert!(resolve_turn_selector(&turns, "99").is_err());
    }
}
