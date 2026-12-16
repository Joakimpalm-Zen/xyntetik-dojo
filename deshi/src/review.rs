//! Read-only code review for working-tree or branch diffs (`/review` and `deshi review`).

use anyhow::{Context, Result, anyhow};
use std::fs;
use std::path::Path;
use std::process::Command;

/// Cap embedded unified diff at 48 KiB (UTF-8 char-boundary safe) so small local
/// models keep headroom for read-only inspection calls and findings.
pub const MAX_REVIEW_DIFF_BYTES: usize = 48 * 1024;

pub const REVIEW_SYSTEM_PROMPT: &str = "\
You are a strict, read-only code reviewer.\n\
You ONLY have read-only tools (outline, read, grep, glob). Do NOT edit files or run commands.\n\
Review the provided git diff carefully. Inspect surrounding files with `read`/`outline`/`grep` \
when needed to verify callers, invariants, or edge cases.\n\
Report only substantive findings (bugs, logic errors, regressions, data loss, security issues, \
concurrency bugs, missing edge-case handling or tests). Skip trivial style nitpicks.\n\
Format each finding clearly as:\n\
- **[SEVERITY] `path/to/file:line`** — concise summary of the bug and concrete fix.\n\
If the diff looks sound with no substantive issues, reply with:\n\
`No findings — LGTM.`";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ReviewArgs {
    pub base: Option<String>,
    pub instructions: Option<String>,
}

pub(crate) enum DiffReviewScope<'a> {
    Worktree,
    Branch(&'a str),
    Staged,
    Turn(&'a str),
}

pub(crate) struct DiffReviewArgs<'a> {
    pub scope: DiffReviewScope<'a>,
    pub commit: bool,
    pub focus: Option<&'a str>,
}

pub(crate) fn parse_diff_review(raw: &str) -> Result<DiffReviewArgs<'_>> {
    let raw = raw.trim();
    let separator = raw.match_indices("--").find_map(|(start, token)| {
        let end = start + token.len();
        let starts_word = start == 0 || raw[..start].ends_with(char::is_whitespace);
        let ends_word = end == raw.len() || raw[end..].starts_with(char::is_whitespace);
        (starts_word && ends_word).then_some((start, end))
    });
    let (options, focus) = if let Some((start, end)) = separator {
        let focus = raw[end..].trim();
        (&raw[..start], (!focus.is_empty()).then_some(focus))
    } else {
        (raw, None)
    };
    let mut args = options.split_whitespace();
    let scope = match args.next() {
        None | Some("worktree") => DiffReviewScope::Worktree,
        Some("branch") => DiffReviewScope::Branch(
            args.next().ok_or_else(|| anyhow!("Branch review requires a base ref."))?,
        ),
        Some("staged") => DiffReviewScope::Staged,
        Some("turn") => DiffReviewScope::Turn(
            args.next().ok_or_else(|| anyhow!("Turn review requires a turn selector."))?,
        ),
        _ => return Err(anyhow!(
            "Usage: /diff review [worktree|branch <ref>|staged|turn <selector>] [--commit] [-- focus]"
        )),
    };
    let commit = match (args.next(), args.next()) {
        (None, None) => false,
        (Some("--commit"), None) if matches!(scope, DiffReviewScope::Staged) => true,
        _ => return Err(anyhow!("Use --commit with staged review. Put review focus after --.")),
    };
    Ok(DiffReviewArgs { scope, commit, focus })
}

/// Parses arguments to `/review [base] [focus instructions...]` or `deshi review [base] ...`.
pub fn parse_review_args(tokens: &[String]) -> Result<ReviewArgs> {
    if tokens.is_empty() {
        return Ok(ReviewArgs {
            base: None,
            instructions: None,
        });
    }
    let mut base: Option<String> = None;
    let mut rest: Vec<String> = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        let tok = tokens[i].as_str();
        if tok == "--base" || tok == "-b" {
            let val = tokens
                .get(i + 1)
                .ok_or_else(|| anyhow!("{tok} requires a git ref argument"))?;
            validate_git_ref(val)?;
            base = Some(val.clone());
            i += 2;
            continue;
        }
        if let Some(val) = tok.strip_prefix("--base=") {
            validate_git_ref(val)?;
            base = Some(val.to_string());
            i += 1;
            continue;
        }
        if base.is_none() && rest.is_empty() && !tok.starts_with('-') {
            validate_git_ref(tok)?;
            base = Some(tok.to_string());
            i += 1;
            continue;
        }
        rest.push(tokens[i].clone());
        i += 1;
    }
    let instructions = if rest.is_empty() {
        None
    } else {
        Some(rest.join(" "))
    };
    Ok(ReviewArgs { base, instructions })
}

fn validate_git_ref(r: &str) -> Result<()> {
    let trimmed = r.trim();
    if trimmed.is_empty() {
        return Err(anyhow!("empty git base reference"));
    }
    if trimmed.starts_with('-') {
        return Err(anyhow!(
            "invalid git base reference '{trimmed}': cannot start with '-'"
        ));
    }
    Ok(())
}

#[derive(Debug, Clone)]
pub struct CollectedDiff {
    pub target_label: String,
    pub stat: String,
    pub diff: String,
    pub untracked_files: Vec<String>,
    pub truncated: bool,
}

impl CollectedDiff {
    pub(crate) fn snapshot(target_label: String, mut diff: String) -> Self {
        let truncated = diff.len() > MAX_REVIEW_DIFF_BYTES;
        if truncated {
            diff.truncate(diff.floor_char_boundary(MAX_REVIEW_DIFF_BYTES));
            diff.push_str("\n\n[diff truncated at 48 KiB]\n");
        }
        Self {
            target_label,
            stat: String::new(),
            diff,
            untracked_files: Vec::new(),
            truncated,
        }
    }

    pub fn is_empty(&self) -> bool {
        self.diff.trim().is_empty() && self.untracked_files.is_empty()
    }
}

/// Collects either the working-tree diff (`base == None`, staged + unstaged + untracked)
/// or a branch diff (`base == Some(ref)`, `<base>...HEAD`).
pub fn collect_git_diff(cwd: &Path, base: Option<&str>) -> Result<CollectedDiff> {
    let inside = Command::new("git")
        .args(["rev-parse", "--is-inside-work-tree"])
        .current_dir(cwd)
        .output()
        .context("failed to run git rev-parse")?;
    if !inside.status.success() {
        return Err(anyhow!(
            "{} is not inside a git repository",
            cwd.display()
        ));
    }

    let (target_label, stat, mut raw_diff, untracked_files) = if let Some(base_ref) = base {
        validate_git_ref(base_ref)?;
        let range = format!("{base_ref}...HEAD");
        let diff_out = run_git_diff(cwd, &["--no-color", &range]).or_else(|_| {
            // Fall back to two-dot range if merge-base doesn't exist (e.g. orphan branch).
            run_git_diff(cwd, &["--no-color", &format!("{base_ref}..HEAD")])
        })?;
        let stat_out = run_git_diff(cwd, &["--stat", &range])
            .or_else(|_| run_git_diff(cwd, &["--stat", &format!("{base_ref}..HEAD")]))
            .unwrap_or_default();
        (
            format!("branch diff against `{base_ref}` ({range})"),
            stat_out,
            diff_out,
            Vec::new(),
        )
    } else {
        let has_head = Command::new("git")
            .args(["rev-parse", "--verify", "HEAD"])
            .current_dir(cwd)
            .output()
            .map(|o| o.status.success())
            .unwrap_or(false);

        let (stat_out, diff_out) = if has_head {
            let s = run_git_diff(cwd, &["--stat", "HEAD"]).unwrap_or_default();
            let d = run_git_diff(cwd, &["--no-color", "HEAD"])?;
            (s, d)
        } else {
            let s_cached = run_git_diff(cwd, &["--stat", "--cached"]).unwrap_or_default();
            let s_work = run_git_diff(cwd, &["--stat"]).unwrap_or_default();
            let d_cached = run_git_diff(cwd, &["--no-color", "--cached"]).unwrap_or_default();
            let d_work = run_git_diff(cwd, &["--no-color"]).unwrap_or_default();
            (format!("{s_cached}{s_work}"), format!("{d_cached}{d_work}"))
        };

        let untracked_raw = run_git(cwd, &["ls-files", "--others", "--exclude-standard"])
            .unwrap_or_default();
        let untracked: Vec<String> = untracked_raw
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(str::to_string)
            .collect();

        // Append bounded previews of small newly created untracked regular text files so the
        // reviewer can inspect them without missing brand-new files. Symlinks are skipped so
        // read-only review never reads files outside the checkout.
        let mut combined = diff_out;
        for rel in untracked.iter().take(10) {
            let full = cwd.join(rel);
            if let Ok(meta) = fs::symlink_metadata(&full) {
                if !meta.file_type().is_symlink() && meta.is_file() && meta.len() <= 8192 {
                    if let Ok(text) = fs::read_to_string(&full) {
                        combined.push_str(&format!("\n--- /dev/null\n+++ b/{rel} (untracked)\n"));
                        for (idx, line) in text.lines().take(200).enumerate() {
                            combined.push_str(&format!("+{:>4}: {line}\n", idx + 1));
                        }
                    }
                }
            }
        }

        (
            "working tree (staged + unstaged)".to_string(),
            stat_out,
            combined,
            untracked,
        )
    };

    let mut truncated = false;
    if raw_diff.len() > MAX_REVIEW_DIFF_BYTES {
        let mut cut = MAX_REVIEW_DIFF_BYTES;
        while cut > 0 && !raw_diff.is_char_boundary(cut) {
            cut -= 1;
        }
        raw_diff.truncate(cut);
        raw_diff.push_str(
            "\n\n[diff truncated at 48 KiB — use read/outline/grep on listed files for remaining hunks]\n",
        );
        truncated = true;
    }

    Ok(CollectedDiff {
        target_label,
        stat,
        diff: raw_diff,
        untracked_files,
        truncated,
    })
}

fn run_git_diff(cwd: &Path, diff_args: &[&str]) -> Result<String> {
    let mut args = vec![
        "-c",
        "diff.external=",
        "-c",
        "core.textconv=",
        "diff",
        "--no-ext-diff",
        "--no-textconv",
    ];
    args.extend_from_slice(diff_args);
    run_git(cwd, &args)
}

fn run_git(cwd: &Path, args: &[&str]) -> Result<String> {
    let out = Command::new("git")
        .args(args)
        .current_dir(cwd)
        .output()
        .with_context(|| format!("failed to run `git {}`", args.join(" ")))?;
    if !out.status.success() {
        let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
        return Err(anyhow!("git {} failed: {stderr}", args.join(" ")));
    }
    Ok(String::from_utf8_lossy(&out.stdout).to_string())
}

pub fn build_review_user_prompt(
    collected: &CollectedDiff,
    extra_instructions: Option<&str>,
) -> String {
    let mut out = format!(
        "Review the following changes ({}). List concrete findings with exact `file:line` references without editing any files.\n",
        collected.target_label
    );
    if let Some(extra) = extra_instructions {
        let trimmed = extra.trim();
        if !trimmed.is_empty() {
            out.push_str(&format!("\nAdditional focus: {trimmed}\n"));
        }
    }
    if !collected.stat.trim().is_empty() {
        out.push_str("\n## Diff Stat\n```\n");
        out.push_str(collected.stat.trim());
        out.push_str("\n```\n");
    }
    if !collected.untracked_files.is_empty() {
        out.push_str("\n## Untracked Files\n");
        for f in &collected.untracked_files {
            out.push_str(&format!("- {f}\n"));
        }
    }
    out.push_str("\n## Unified Diff\n```diff\n");
    out.push_str(collected.diff.trim());
    out.push_str("\n```\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::tempdir;

    #[test]
    fn diff_review_uses_a_standalone_focus_separator() {
        let default = parse_diff_review("-- check  error handling").unwrap();
        assert!(matches!(default.scope, DiffReviewScope::Worktree));
        assert_eq!(default.focus, Some("check  error handling"));

        let staged = parse_diff_review("staged\t--commit\t--\tverify -- policy").unwrap();
        assert!(matches!(staged.scope, DiffReviewScope::Staged));
        assert!(staged.commit);
        assert_eq!(staged.focus, Some("verify -- policy"));

        let trailing = parse_diff_review("staged --  ").unwrap();
        assert!(matches!(trailing.scope, DiffReviewScope::Staged));
        assert_eq!(trailing.focus, None);
        assert_eq!(parse_diff_review("--").unwrap().focus, None);

        let branch = parse_diff_review("branch release--old -- check").unwrap();
        assert!(matches!(branch.scope, DiffReviewScope::Branch("release--old")));
        assert_eq!(branch.focus, Some("check"));
        assert!(parse_diff_review("worktree --commit").is_err());
    }

    fn git_ok(cwd: &Path, args: &[&str]) {
        let out = Command::new("git")
            .args(args)
            .current_dir(cwd)
            .env("GIT_AUTHOR_NAME", "Test")
            .env("GIT_AUTHOR_EMAIL", "test@example.com")
            .env("GIT_COMMITTER_NAME", "Test")
            .env("GIT_COMMITTER_EMAIL", "test@example.com")
            .output()
            .unwrap();
        assert!(
            out.status.success(),
            "git {:?} failed: {}",
            args,
            String::from_utf8_lossy(&out.stderr)
        );
    }

    #[test]
    fn parses_review_args_and_rejects_flag_injection() {
        let empty = parse_review_args(&[]).unwrap();
        assert_eq!(empty.base, None);
        assert_eq!(empty.instructions, None);

        let with_base = parse_review_args(&[
            "origin/main".into(),
            "focus".into(),
            "on".into(),
            "auth".into(),
        ])
        .unwrap();
        assert_eq!(with_base.base.as_deref(), Some("origin/main"));
        assert_eq!(with_base.instructions.as_deref(), Some("focus on auth"));

        let flag_base = parse_review_args(&["--base".into(), "main".into()]).unwrap();
        assert_eq!(flag_base.base.as_deref(), Some("main"));

        assert!(parse_review_args(&["--base".into(), "--evil".into()]).is_err());
    }

    #[test]
    fn collects_working_tree_and_branch_diffs() {
        let dir = tempdir().unwrap();
        let cwd = dir.path();
        git_ok(cwd, &["init", "-b", "main"]);
        fs::write(cwd.join("lib.rs"), "pub fn add(a: i32, b: i32) -> i32 { a + b }\n").unwrap();
        git_ok(cwd, &["add", "lib.rs"]);
        git_ok(cwd, &["commit", "-m", "initial"]);

        // Clean repo -> empty working diff.
        let clean = collect_git_diff(cwd, None).unwrap();
        assert!(clean.is_empty());

        // Branch diff against main.
        git_ok(cwd, &["checkout", "-b", "feat/bug"]);
        fs::write(cwd.join("lib.rs"), "pub fn add(a: i32, b: i32) -> i32 { a - b }\n").unwrap();
        git_ok(cwd, &["add", "lib.rs"]);
        git_ok(cwd, &["commit", "-m", "introduce bug"]);

        let branch_diff = collect_git_diff(cwd, Some("main")).unwrap();
        assert!(!branch_diff.is_empty());
        assert!(branch_diff.diff.contains("-pub fn add(a: i32, b: i32) -> i32 { a + b }"));
        assert!(branch_diff.diff.contains("+pub fn add(a: i32, b: i32) -> i32 { a - b }"));

        // Working tree diff with untracked file.
        fs::write(cwd.join("new_helper.rs"), "pub fn helper() {}\n").unwrap();
        let work_diff = collect_git_diff(cwd, None).unwrap();
        assert!(!work_diff.is_empty());
        assert_eq!(work_diff.untracked_files, vec!["new_helper.rs"]);
        assert!(work_diff.diff.contains("new_helper.rs"));

        // External diff helpers must not execute during read-only review, and untracked symlinks
        // must not leak files outside the checkout.
        let marker = cwd.join(".ext-diff-ran");
        let ext_script = format!("touch {} && false", marker.display());
        git_ok(cwd, &["config", "diff.external", &ext_script]);
        fs::write(cwd.join("lib.rs"), "pub fn add(a: i32, b: i32) -> i32 { a * b }\n").unwrap();

        #[cfg(unix)]
        {
            let outside = tempdir().unwrap();
            let secret = outside.path().join("secret.txt");
            fs::write(&secret, "TOP_SECRET_OUTSIDE_REPO\n").unwrap();
            std::os::unix::fs::symlink(&secret, cwd.join("leak_link.txt")).unwrap();
        }

        let safe_diff = collect_git_diff(cwd, None).unwrap();
        assert!(!marker.exists(), "git diff.external must not execute");
        assert!(safe_diff.diff.contains("+pub fn add(a: i32, b: i32) -> i32 { a * b }"));
        assert!(
            !safe_diff.diff.contains("TOP_SECRET_OUTSIDE_REPO"),
            "untracked symlink target must not be read into review diff"
        );
    }
}
