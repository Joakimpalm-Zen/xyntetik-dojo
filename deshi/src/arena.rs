use anyhow::{Context, Result, anyhow, bail};
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Debug, PartialEq, Eq)]
pub(crate) struct ArenaRequest {
    pub(crate) models: Vec<String>,
    pub(crate) verify: Option<String>,
    pub(crate) prompt: String,
}

impl ArenaRequest {
    /// Syntax: /arena --models model-a,model-b [--verify test command] -- task.
    pub(crate) fn parse(line: &str) -> Result<Self> {
        let (options, prompt) = line
            .trim()
            .split_once(" -- ")
            .ok_or_else(|| anyhow!("Usage: /arena --models A,B [--verify command] -- task"))?;
        let models = options
            .strip_prefix("--models ")
            .ok_or_else(|| anyhow!("Arena requires --models A,B"))?;
        let mut fields = models.trim_start().splitn(2, char::is_whitespace);
        let mut selected = Vec::new();
        for model in fields
            .next()
            .unwrap_or("")
            .split(',')
            .map(str::trim)
            .filter(|model| !model.is_empty())
        {
            if !selected.iter().any(|existing| existing == model) {
                selected.push(model.to_string());
            }
        }
        let verify = match fields
            .next()
            .map(str::trim)
            .filter(|value| !value.is_empty())
        {
            Some(value) => Some(
                value
                    .strip_prefix("--verify ")
                    .map(str::trim)
                    .filter(|command| !command.is_empty())
                    .ok_or_else(|| anyhow!("Expected --verify followed by a test command"))?
                    .to_string(),
            ),
            None => None,
        };
        if selected.len() < 2 || prompt.trim().is_empty() {
            bail!("Arena requires at least two distinct models and a non-empty task.");
        }
        Ok(Self {
            models: selected,
            verify,
            prompt: prompt.to_string(),
        })
    }
}

/// All candidates check out the same immutable commit in different linked worktrees.
#[derive(Clone)]
pub(crate) struct ArenaWorktrees {
    pub(crate) base: String,
    pub(crate) paths: Vec<PathBuf>,
    root: PathBuf,
    repository: PathBuf,
}

impl ArenaWorktrees {
    pub(crate) fn create(cwd: &Path, candidates: usize) -> Result<Self> {
        if candidates < 2 {
            bail!("Arena requires at least two worktrees.");
        }
        let repository = PathBuf::from(git_text(cwd, &["rev-parse", "--show-toplevel"])?);
        let diff = crate::diff::collect_working_tree_diff(&repository);
        if !diff.errors.is_empty() {
            bail!(
                "Could not verify the arena baseline: {}",
                diff.errors.join("; ")
            );
        }
        if !diff.is_clean() {
            bail!("Arena needs a clean working tree so every model starts from the same commit.");
        }
        let base = git_text(&repository, &["rev-parse", "--verify", "HEAD"])?;
        let root = tempfile::Builder::new()
            .prefix("deshi-arena-")
            .tempdir()?
            .keep();
        let mut arena = Self {
            base,
            paths: Vec::new(),
            root,
            repository,
        };
        for index in 0..candidates {
            let path = arena.root.join(format!("candidate-{}", index + 1));
            if let Err(error) = git_text(
                &arena.repository,
                &[
                    "worktree",
                    "add",
                    "--detach",
                    path.to_str()
                        .ok_or_else(|| anyhow!("Invalid arena worktree path"))?,
                    &arena.base,
                ],
            ) {
                let _ = arena.remove_clean();
                return Err(error);
            }
            arena.paths.push(path);
        }
        Ok(arena)
    }

    /// Merge the winning candidate into the original checkout.
    ///
    /// Fails closed: the original checkout must still sit at the arena base,
    /// the source and the winner worktrees must both be clean, and the
    /// winner must have a commit after the base. The merge is a fast-forward
    /// only, using the resolved winner SHA; no force and no cleanup.
    pub(crate) fn merge_winner(&self, candidate: usize) -> Result<String> {
        if candidate < 1 || candidate > self.paths.len() {
            bail!("Arena candidate index must be between 1 and {}", self.paths.len());
        }
        let winner_path = &self.paths[candidate - 1];

        // The original checkout must still be at the arena base commit.
        let source_head = git_text(&self.repository, &["rev-parse", "HEAD"])?;
        if source_head != self.base {
            bail!(
                "The original checkout moved since the arena was created (base {}, got {})",
                self.base,
                source_head
            );
        }

        // The original checkout and the winner must both be clean, using the
        // shared safe diff helper (errors or a non-repository must fail closed).
        let source_diff = crate::diff::collect_working_tree_diff(&self.repository);
        if !source_diff.errors.is_empty() {
            bail!(
                "Could not verify the original checkout: {}",
                source_diff.errors.join("; ")
            );
        }
        if !source_diff.is_git_repo {
            bail!("The original checkout is not a git repository");
        }
        if !source_diff.is_clean() {
            bail!("The original checkout has uncommitted changes; refusing to merge");
        }

        let winner_diff = crate::diff::collect_working_tree_diff(winner_path);
        if !winner_diff.errors.is_empty() {
            bail!(
                "Could not verify the candidate worktree: {}",
                winner_diff.errors.join("; ")
            );
        }
        if !winner_diff.is_git_repo {
            bail!("The candidate worktree is not a git repository");
        }
        if !winner_diff.is_clean() {
            bail!(
                "Candidate {candidate} contains uncommitted changes; review and commit them in the candidate worktree first"
            );
        }

        // The winner must have a commit after the arena base.
        let winner_sha = git_text(winner_path, &["rev-parse", "HEAD"])?;
        let new_commits = git_text(
            winner_path,
            &["rev-list", "--count", &format!("{}..{}", self.base, winner_sha)],
        )?;
        if new_commits.trim() == "0" {
            bail!("Candidate {candidate} has no commits after the arena base");
        }

        git_text(&self.repository, &["merge", "--ff-only", &winner_sha])?;
        let merged_sha = git_text(&self.repository, &["rev-parse", "HEAD"])?;
        Ok(merged_sha)
    }

    /// Remove only clean worktrees. Leave any candidate changes available for review.
    pub(crate) fn remove_clean(&self) -> Result<()> {
        let mut failures = Vec::new();
        for path in &self.paths {
            if let Err(error) = git_text(
                &self.repository,
                &["worktree", "remove", &path.to_string_lossy()],
            ) {
                failures.push(error.to_string());
            }
        }
        if failures.is_empty() {
            std::fs::remove_dir(&self.root)?;
            Ok(())
        } else {
            Err(anyhow!(
                "Some arena worktrees were retained: {}",
                failures.join("; ")
            ))
        }
    }
}

/// One candidate's arena report row.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct ArenaCandidateReport {
    /// Model that ran in the candidate.
    pub(crate) model: String,
    /// Linked worktree path for the candidate.
    pub(crate) worktree: PathBuf,
    /// Number of changed files reported by the candidate.
    pub(crate) changed_files: usize,
    /// Added lines reported by the candidate.
    pub(crate) additions: usize,
    /// Removed lines reported by the candidate.
    pub(crate) deletions: usize,
    /// The verifier exit code is `None` when the verifier was skipped.
    pub(crate) verifier_exit_code: Option<i32>,
    /// Optional error reported by the candidate.
    pub(crate) error: Option<String>,
    /// Prompt tokens consumed by the candidate.
    pub(crate) prompt_tokens: u64,
    /// Completion tokens consumed by the candidate.
    pub(crate) completion_tokens: u64,
    /// Elapsed runtime in seconds.
    pub(crate) elapsed_seconds: f64,
}

/// Render one readable row per candidate.
pub(crate) fn format_arena_report(candidates: &[ArenaCandidateReport]) -> String {
    let mut rows = Vec::new();
    for candidate in candidates {
        let worktree = candidate.worktree.to_string_lossy();
        let verifier = match candidate.verifier_exit_code {
            None => "skipped".to_string(),
            Some(0) => "exit 0".to_string(),
            Some(code) => format!("exit {code} (failed)"),
        };
        let outcome = candidate
            .error
            .as_ref()
            .map(|error| format!("error: {error:?}"))
            .unwrap_or_else(|| "ok".to_string());
        // Model, path and error are debug-escaped so control codes cannot execute.
        rows.push(format!(
            "{model:?} | worktree {worktree:?} | files={files} +{additions} -{deletions} | verifier={verifier} | tokens={prompt}+{completion} | elapsed={elapsed:.1}s | {outcome}",
            model = candidate.model,
            worktree = worktree,
            files = candidate.changed_files,
            additions = candidate.additions,
            deletions = candidate.deletions,
            prompt = candidate.prompt_tokens,
            completion = candidate.completion_tokens,
            elapsed = candidate.elapsed_seconds,
        ));
    }
    rows.join("\n")
}

impl ArenaCandidateReport {
    /// Record the candidate's working-tree diff.
    ///
    /// `changed_files` counts tracked and untracked files; `additions` and
    /// `deletions` are tracked-line totals from the
    /// unified diff. On errors (or a non-git-repository worktree), returns a
    /// descriptive error without overwriting the existing counts.
    pub(crate) fn record_diff(&mut self) -> Result<()> {
        let diff = crate::diff::collect_working_tree_diff(&self.worktree);
        if !diff.errors.is_empty() {
            bail!(
                "Could not record arena candidate diff: {}",
                diff.errors.join("; ")
            );
        }
        if !diff.is_git_repo {
            bail!("Could not record arena candidate diff: worktree is not a git repository");
        }
        // Porcelain status may show just one entry for a new directory.
        let changed_files = diff
            .status_lines
            .iter()
            .filter(|line| !line.starts_with("?? "))
            .count()
            + diff.untracked_files.len();
        // Count +/- only inside unified-diff hunks, so a content line that
        // starts with `++` or `--` is not mistaken for a `+++`/`---` header.
        let mut additions = 0usize;
        let mut deletions = 0usize;
        let mut in_hunk = false;
        for line in diff.diff_text.lines() {
            if line.starts_with("diff --git ") {
                in_hunk = false;
                continue;
            }
            if line.starts_with("@@") {
                in_hunk = true;
                continue;
            }
            if !in_hunk {
                // File headers and metadata outside a hunk are not content.
                continue;
            }
            if line.starts_with('+') {
                additions += 1;
            } else if line.starts_with('-') {
                deletions += 1;
            }
        }
        self.changed_files = changed_files;
        self.additions = additions;
        self.deletions = deletions;
        Ok(())
    }

    /// Run the verifier command for this candidate.
    ///
    /// Uses the shared process-group cleanup and bounded output capture with
    /// a 60s timeout and Ctrl-C cancellation. The verifier is skipped when the
    /// candidate already failed (the report carries an error). Exit 0 is
    /// recorded on Passed. For Failed, only the exact "exit N" summary shape
    /// is parsed into the exit field; timeout/signal summaries, cancellation
    /// and startup errors are recorded as errors without inventing an exit
    /// code. No verifier output is printed. The command is accepted only as
    /// the operator-provided one; approval and call site come later.
    pub(crate) async fn run_verifier(&mut self, command: &str) {
        if self.error.is_some() {
            // The candidate already failed; do not run the verifier.
            return;
        }
        let cancel = async { let _ = tokio::signal::ctrl_c().await; };
        let outcome = crate::goal::run_command_verifier(&self.worktree, command, 60, cancel).await;
        match outcome {
            Err(e) => {
                self.error = Some(format!("verifier startup error: {e}"));
            }
            Ok(crate::goal::CommandVerifyOutcome::Cancelled) => {
                self.error = Some("verifier cancelled".to_string());
            }
            Ok(crate::goal::CommandVerifyOutcome::Passed { .. }) => {
                self.verifier_exit_code = Some(0);
            }
            Ok(crate::goal::CommandVerifyOutcome::Failed { summary, .. }) => {
                if let Some(code) = parse_exit_code_summary(&summary) {
                    self.verifier_exit_code = Some(code);
                } else {
                    self.error = Some(format!("verifier failed: {summary}"));
                }
            }
        }
    }
}

/// Parse only the exact "exit N" summary shape; anything else is not an exit code.
fn parse_exit_code_summary(summary: &str) -> Option<i32> {
    let rest = summary.strip_prefix("exit ")?;
    rest.parse::<i32>().ok()
}

/// Build and run one candidate model in the given worktree.
///
/// Clones the caller's CLI and makes the run isolated: exact model, exact
/// worktree, print mode and no session; session/resume/fork/add-dir/Dojo and
/// memory/MCP/LSP options are cleared or disabled. The caller-selected
/// permission mode and tool allow/deny lists are preserved exactly; the
/// arena never sets Auto or skip-permissions. Elapsed seconds and record_diff
/// are collected even after generation errors, preserving both errors. No
/// verifier is executed in this step.
pub(crate) async fn run_arena_candidate(
    base_cli: &crate::config::Cli,
    model: &str,
    worktree: &Path,
    prompt: &str,
) -> ArenaCandidateReport {
    let mut task_cli = base_cli.clone();
    task_cli.model = Some(model.to_string());
    task_cli.cwd = Some(worktree.to_path_buf());
    task_cli.print_mode = true;
    task_cli.no_session = true;
    task_cli.continue_session = false;
    task_cli.resume = None;
    task_cli.session = None;
    task_cli.fork = None;
    task_cli.session_id = None;
    task_cli.add_dirs = Vec::new();
    task_cli.dojo_token = None;
    task_cli.dojo_pane = None;
    task_cli.no_memory = true;
    task_cli.no_mcp = true;
    task_cli.lsp = false;
    // Permission mode and tool allow/deny lists are kept exactly as the
    // caller provided them; this step never sets Auto or skip-permissions.

    let mut report = ArenaCandidateReport {
        model: model.to_string(),
        worktree: worktree.to_path_buf(),
        changed_files: 0,
        additions: 0,
        deletions: 0,
        verifier_exit_code: None,
        error: None,
        prompt_tokens: 0,
        completion_tokens: 0,
        elapsed_seconds: 0.0,
    };

    let t0 = std::time::Instant::now();
    let mut generation_error = None;
    let mut metrics = crate::telemetry::SessionMetrics::default();
    match crate::agent::Agent::from_cli(&task_cli).await {
        Ok(mut agent) => {
            if let Err(e) = agent.run_prompt(prompt).await {
                generation_error = Some(e.to_string());
            }
            agent.shutdown().await;
            metrics = agent.metrics;
        }
        Err(e) => {
            generation_error = Some(e.to_string());
        }
    }
    report.elapsed_seconds = t0.elapsed().as_secs_f64();
    report.prompt_tokens = metrics.prompt_tokens;
    report.completion_tokens = metrics.completion_tokens;

    // Collect the candidate's diff even after generation errors.
    let mut record_error = None;
    if let Err(e) = report.record_diff() {
        record_error = Some(e.to_string());
    }
    report.error = match (generation_error, record_error) {
        (Some(g), Some(r)) => Some(format!("{g}; {r}")),
        (Some(g), None) => Some(g),
        (None, Some(r)) => Some(r),
        (None, None) => None,
    };
    report
}

fn git_text(cwd: &Path, args: &[&str]) -> Result<String> {
    let output = Command::new("git")
        .args(["--no-pager", "-c", "core.fsmonitor=false"])
        .args(args)
        .current_dir(cwd)
        .output()
        .context("Could not run Git")?;
    if !output.status.success() {
        bail!(
            "git {} failed: {}",
            args[0],
            String::from_utf8_lossy(&output.stderr).trim()
        );
    }
    Ok(String::from_utf8(output.stdout)?
        .trim_end_matches(['\n', '\r'])
        .to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_distinct_models_and_preserves_task_text() {
        let args =
            ArenaRequest::parse("--models a,b,a --verify cargo test -- Keep  interior spaces")
                .unwrap();
        assert_eq!(args.models, ["a", "b"]);
        assert_eq!(args.verify.as_deref(), Some("cargo test"));
        assert_eq!(args.prompt, "Keep  interior spaces");
        assert!(ArenaRequest::parse("--models a,a -- task").is_err());
    }

    #[test]
    fn format_arena_report_distinguishes_verifier_outcomes_and_escapes_controls() {
        let candidates = vec![
            ArenaCandidateReport {
                model: "model-a".into(),
                worktree: PathBuf::from("/tmp/candidate-a"),
                changed_files: 2,
                additions: 9,
                deletions: 3,
                verifier_exit_code: Some(0),
                error: None,
                prompt_tokens: 120,
                completion_tokens: 45,
                elapsed_seconds: 1.5,
            },
            ArenaCandidateReport {
                model: "model-b".into(),
                worktree: PathBuf::from("/tmp/candidate-b"),
                changed_files: 1,
                additions: 4,
                deletions: 7,
                verifier_exit_code: Some(1),
                error: Some("exit 1 from cargo test".into()),
                prompt_tokens: 80,
                completion_tokens: 20,
                elapsed_seconds: 2.5,
            },
            ArenaCandidateReport {
                model: "model-c".into(),
                worktree: PathBuf::from("/tmp/candidate-c"),
                changed_files: 0,
                additions: 0,
                deletions: 0,
                verifier_exit_code: None,
                error: Some("baseline check failed".into()),
                prompt_tokens: 10,
                completion_tokens: 2,
                elapsed_seconds: 0.5,
            },
        ];
        let output = format_arena_report(&candidates);
        assert!(output.contains("model-a"));
        assert!(output.contains("model-b"));
        assert!(output.contains("model-c"));
        assert!(output.contains("exit 0"));
        assert!(output.contains("exit 1 (failed)"));
        assert!(output.contains("verifier=skipped"));
        assert!(output.contains("/tmp/candidate-a"));
        assert!(output.contains("+9 -3"));
        assert!(output.contains("+4 -7"));
        assert!(output.contains("120+45"));
        assert!(output.contains("1.5s"));
        assert!(output.contains("exit 1 from cargo test"));
        assert!(output.contains("baseline check failed"));

        // Control codes in model/path/error stay escaped in the rendered output.
        let escaped = vec![ArenaCandidateReport {
            model: "bad\u{1b}[31m\nmodel".into(),
            worktree: PathBuf::from("/tmp/\u{1b}escape"),
            changed_files: 1,
            additions: 1,
            deletions: 0,
            verifier_exit_code: Some(0),
            error: Some("raw \u{1b}[31m control".into()),
            prompt_tokens: 1,
            completion_tokens: 1,
            elapsed_seconds: 0.1,
        }];
        let escaped_output = format_arena_report(&escaped);
        // Raw control characters must never appear in the rendered output.
        assert!(!escaped_output.contains('\u{1b}'));
        assert!(!escaped_output.contains('\n'));
        // The Debug-escaped forms must be visible instead.
        assert!(escaped_output.contains("\\u{1b}[31m"));
        assert!(escaped_output.contains("\\nmodel"));
    }

    #[test]
    fn record_diff_counts_files_and_lines_independent_of_git_display_settings() {
        let repo = tempfile::tempdir().unwrap();
        git_text(repo.path(), &["init", "--quiet"]).unwrap();
        git_text(repo.path(), &["config", "user.name", "Test"]).unwrap();
        git_text(repo.path(), &["config", "user.email", "test@example.com"]).unwrap();
        std::fs::write(repo.path().join("tracked.txt"), "alpha\nbeta\n--minus\n").unwrap();
        git_text(repo.path(), &["add", "tracked.txt"]).unwrap();
        git_text(repo.path(), &["commit", "-m", "Initial"]).unwrap();

        // Change source lines starting with `--` and `++`.
        std::fs::write(repo.path().join("tracked.txt"), "alpha\nbeta\n--added-line\n++added-line\n").unwrap();
        std::fs::create_dir(repo.path().join("new")).unwrap();
        std::fs::write(repo.path().join("new/a.txt"), "a\n").unwrap();
        std::fs::write(repo.path().join("new/b.txt"), "b\n").unwrap();
        git_text(repo.path(), &["config", "color.diff", "always"]).unwrap();

        let mut candidate = ArenaCandidateReport {
            model: "test-model".into(),
            worktree: repo.path().to_path_buf(),
            changed_files: 0,
            additions: 0,
            deletions: 0,
            verifier_exit_code: None,
            error: None,
            prompt_tokens: 0,
            completion_tokens: 0,
            elapsed_seconds: 0.0,
        };
        candidate.record_diff().unwrap();
        assert_eq!(candidate.changed_files, 3);
        // The tracked change replaces the `--minus` deletion with two added
        // lines whose content starts with `--` and `++`.
        assert_eq!(candidate.additions, 2);
        assert_eq!(candidate.deletions, 1);
        // Untracked file lines do not contribute to +/- totals.
    }

    #[test]
    fn record_diff_keeps_existing_counts_on_error() {
        // A candidate worktree whose path does not exist cannot be read, so
        // the diff reports errors and the existing counts must be kept.
        let repo = tempfile::tempdir().unwrap();
        let missing = repo.path().join("missing-worktree");
        let mut candidate = ArenaCandidateReport {
            model: "test-model".into(),
            worktree: missing,
            changed_files: 7,
            additions: 4,
            deletions: 3,
            verifier_exit_code: None,
            error: None,
            prompt_tokens: 0,
            completion_tokens: 0,
            elapsed_seconds: 0.0,
        };
        assert!(candidate.record_diff().is_err());
        assert_eq!(candidate.changed_files, 7);
        assert_eq!(candidate.additions, 4);
        assert_eq!(candidate.deletions, 3);
    }

    #[test]
    fn record_diff_rejects_non_repo_worktree() {
        // A directory that is not a git repository must be rejected even
        // when the diff reports no errors.
        let repo = tempfile::tempdir().unwrap();
        std::fs::write(repo.path().join("file.txt"), "content\n").unwrap();
        let mut candidate = ArenaCandidateReport {
            model: "test-model".into(),
            worktree: repo.path().to_path_buf(),
            changed_files: 7,
            additions: 4,
            deletions: 3,
            verifier_exit_code: None,
            error: None,
            prompt_tokens: 0,
            completion_tokens: 0,
            elapsed_seconds: 0.0,
        };
        assert!(candidate.record_diff().is_err());
        assert_eq!(candidate.changed_files, 7);
        assert_eq!(candidate.additions, 4);
        assert_eq!(candidate.deletions, 3);
    }

    #[tokio::test]
    async fn run_verifier_records_exit_zero_and_exit_seven() {
        fn candidate(name: &str) -> ArenaCandidateReport {
            ArenaCandidateReport {
                model: name.into(),
                worktree: PathBuf::from("."),
                changed_files: 0,
                additions: 0,
                deletions: 0,
                verifier_exit_code: None,
                error: None,
                prompt_tokens: 0,
                completion_tokens: 0,
                elapsed_seconds: 0.0,
            }
        }

        let mut passing = candidate("m-a");
        passing.run_verifier("exit 0").await;
        assert_eq!(passing.verifier_exit_code, Some(0));
        assert_eq!(passing.error, None);

        let mut failing = candidate("m-b");
        failing.run_verifier("exit 7").await;
        assert_eq!(failing.verifier_exit_code, Some(7));
        assert_eq!(failing.error, None);
    }

    #[test]
    fn merge_winner_merges_committed_candidate_and_refuses_dirty_winner_or_moved_base() {
        let repo = tempfile::tempdir().unwrap();
        git_text(repo.path(), &["init", "--quiet"]).unwrap();
        git_text(repo.path(), &["config", "user.name", "Test"]).unwrap();
        git_text(repo.path(), &["config", "user.email", "test@example.com"]).unwrap();
        std::fs::write(repo.path().join("input"), "original\n").unwrap();
        git_text(repo.path(), &["add", "input"]).unwrap();
        git_text(repo.path(), &["commit", "-m", "Initial"]).unwrap();
        let arena = ArenaWorktrees::create(repo.path(), 2).unwrap();

        // A dirty candidate must be refused with a clear message before any
        // merge happens.
        let dirty_path = arena.paths[1].clone();
        std::fs::write(dirty_path.join("input"), "dirty-candidate\n").unwrap();
        let dirty_error = arena
            .merge_winner(2)
            .expect_err("dirty winner must be refused");
        assert!(
            dirty_error.to_string().contains("uncommitted changes"),
            "unexpected error: {dirty_error}"
        );
        assert_eq!(
            std::fs::read_to_string(dirty_path.join("input")).unwrap(),
            "dirty-candidate\n"
        );

        // Commit a change in candidate 1's worktree, then merge it.
        let winner_path = arena.paths[0].clone();
        std::fs::write(winner_path.join("input"), "candidate-one\n").unwrap();
        git_text(&winner_path, &["add", "input"]).unwrap();
        git_text(&winner_path, &["commit", "-m", "Candidate one"]).unwrap();
        let expected_sha = git_text(&winner_path, &["rev-parse", "HEAD"]).unwrap();

        let merged_sha = arena.merge_winner(1).unwrap();
        assert_eq!(merged_sha, expected_sha);
        assert_eq!(git_text(repo.path(), &["rev-parse", "HEAD"]).unwrap(), expected_sha);
        assert_eq!(
            std::fs::read_to_string(repo.path().join("input")).unwrap(),
            "candidate-one\n"
        );

        // Moving the original checkout's HEAD off the arena base must be refused.
        std::fs::write(repo.path().join("moved.txt"), "moved\n").unwrap();
        git_text(repo.path(), &["add", "moved.txt"]).unwrap();
        git_text(repo.path(), &["commit", "-m", "Moved"]).unwrap();
        let moved_error = arena
            .merge_winner(1)
            .expect_err("moved base must be refused");
        assert!(
            moved_error.to_string().contains("moved since"),
            "unexpected error: {moved_error}"
        );

        // Clean up the retained worktrees and temporary root.
        for path in &arena.paths {
            let _ = git_text(
                repo.path(),
                &["worktree", "remove", "--force", path.to_string_lossy().as_ref()],
            );
        }
        std::fs::remove_dir(arena.root).unwrap();
    }

    #[test]
    fn merge_winner_rejects_invalid_one_based_index() {
        let repo = tempfile::tempdir().unwrap();
        git_text(repo.path(), &["init", "--quiet"]).unwrap();
        git_text(repo.path(), &["config", "user.name", "Test"]).unwrap();
        git_text(repo.path(), &["config", "user.email", "test@example.com"]).unwrap();
        std::fs::write(repo.path().join("input"), "original\n").unwrap();
        git_text(repo.path(), &["add", "input"]).unwrap();
        git_text(repo.path(), &["commit", "-m", "Initial"]).unwrap();
        let arena = ArenaWorktrees::create(repo.path(), 2).unwrap();

        assert!(arena.merge_winner(0).is_err());
        assert!(arena.merge_winner(3).is_err());

        for path in &arena.paths {
            let _ = git_text(
                repo.path(),
                &["worktree", "remove", "--force", path.to_string_lossy().as_ref()],
            );
        }
        std::fs::remove_dir(arena.root).unwrap();
    }

    #[test]
    fn worktrees_share_exact_base_and_cleanup_preserves_candidate_changes() {
        let repo = tempfile::tempdir().unwrap();
        git_text(repo.path(), &["init", "--quiet"]).unwrap();
        git_text(repo.path(), &["config", "user.name", "Test"]).unwrap();
        git_text(repo.path(), &["config", "user.email", "test@example.com"]).unwrap();
        std::fs::write(repo.path().join("input"), "original\n").unwrap();
        git_text(repo.path(), &["add", "input"]).unwrap();
        git_text(repo.path(), &["commit", "-m", "Initial"]).unwrap();
        let arena = ArenaWorktrees::create(repo.path(), 2).unwrap();
        assert_ne!(arena.paths[0], arena.paths[1]);
        for path in &arena.paths {
            assert_eq!(git_text(path, &["rev-parse", "HEAD"]).unwrap(), arena.base);
        }
        std::fs::write(arena.paths[1].join("input"), "candidate\n").unwrap();
        assert!(arena.remove_clean().is_err());
        assert!(!arena.paths[0].exists());
        assert_eq!(
            std::fs::read_to_string(arena.paths[1].join("input")).unwrap(),
            "candidate\n"
        );
        assert_eq!(
            std::fs::read_to_string(repo.path().join("input")).unwrap(),
            "original\n"
        );
        std::fs::write(arena.paths[1].join("input"), "original\n").unwrap();
        git_text(
            repo.path(),
            &["worktree", "remove", &arena.paths[1].to_string_lossy()],
        )
        .unwrap();
        std::fs::remove_dir(arena.root).unwrap();
    }
}
