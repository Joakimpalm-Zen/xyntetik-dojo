use crate::agent::Agent;
use crate::config::{Cli, PermissionMode, ThinkingDisplay};
use crate::ui::Theme;
use anyhow::{Context, Result};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::{Component, Path};
use std::process::Command;
use std::time::Instant;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalSuite {
    pub name: String,
    #[serde(default)]
    pub description: String,
    pub tasks: Vec<EvalTask>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalTask {
    pub id: String,
    pub prompt: String,
    /// Initial workspace files populated into an isolated temp directory.
    #[serde(default)]
    pub files: BTreeMap<String, String>,
    /// Verification fixtures installed after the agent has finished.
    #[serde(default)]
    pub verify_files: BTreeMap<String, String>,
    /// Shell verification command; exit 0 means the task passed.
    pub verify_command: String,
    /// Optional per-task max tool steps override.
    #[serde(default)]
    pub max_steps: Option<usize>,
    #[serde(default)]
    pub min_steps: usize,
    #[serde(default)]
    pub max_edit_failures: Option<u64>,
    #[serde(default)]
    pub require_edit: bool,
    pub edit_target: Option<String>,
    pub verify_build: Option<String>,
    #[serde(default)]
    pub require_compaction_before_write: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalTaskResult {
    pub id: String,
    pub passed: bool,
    pub verify_exit: i32,
    pub verify_output: String,
    pub turns: u64,
    pub main_rounds: usize,
    pub compactions: usize,
    pub inconclusive: bool,
    pub stop_reason: Option<String>,
    pub tool_calls: u64,
    pub edit_failures: Option<u64>,
    pub edits: Option<crate::events::EditCounts>,
    pub edit_emitted: Option<u64>,
    #[serde(flatten)]
    pub evidence: Evidence,
    pub prompt_tokens: u64,
    pub cached_tokens: u64,
    pub cache_hit_pct: f64,
    pub reasoning_tokens: u64,
    pub visible_tokens: u64,
    pub avg_decode_tok_s: f64,
    pub avg_prefill_tok_s: f64,
    pub loop_guard_interventions: u64,
    pub closure_events: u64,
    pub wall_seconds: f64,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct EvalReport {
    pub suite: String,
    pub timestamp: DateTime<Utc>,
    pub base_url: String,
    pub model: String,
    pub total_tasks: usize,
    pub passed_tasks: usize,
    pub pass_rate_pct: f64,
    pub avg_decode_tok_s: f64,
    pub overall_cache_hit_pct: f64,
    pub total_tokens: u64,
    pub total_reasoning_tokens: u64,
    pub total_edit_failures: Option<u64>,
    pub results: Vec<EvalTaskResult>,
}

/// Keep the final file check independent of both the worker's stop reason
/// and the method it chose. Unknown evidence serializes as null.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Evidence {
    pub file_passed: bool,
    pub edit_instruction_followed: Option<bool>,
    pub first_edit_round: Option<usize>,
    pub calls_before_edit: Option<usize>,
    pub edit_survived: Option<bool>,
    pub worker_build_rerun: Option<bool>,
    pub worker_rerun_success: Option<bool>,
    pub build_unchanged: Option<bool>,
    pub repair_passed: Option<bool>,
}

impl Evidence {
    fn observe(&mut self, agent: &Agent, task: &EvalTask, root: &Path) {
        let rounds = agent.messages.iter().enumerate()
            .filter(|(_, m)| m.role == "assistant").collect::<Vec<_>>();
        let complete = agent.compactions == 0 && rounds.len() == agent.main_rounds;
        let mut calls = 0;
        let mut targets = 0;
        let mut unknown = 0;
        let mut replacement = None;
        let mut builds = 0;
        let mut opaque_shell = false;
        for (i, (index, round)) in rounds.iter().enumerate() {
            let results = &agent.messages[index + 1..];
            for call in round.tool_calls.iter().flatten() {
                let args = serde_json::from_str::<serde_json::Value>(&call.function.arguments).unwrap_or_default();
                if call.function.name == "edit" {
                    if complete && self.first_edit_round.is_none() {
                        self.first_edit_round = Some(i + 1);
                        self.calls_before_edit = Some(calls);
                    }
                    if let Some(target) = &task.edit_target {
                        match args["path"].as_str().map(Path::new) {
                            Some(path) if root.join(path) == root.join(target) => {
                                targets += 1;
                                replacement = Some(args);
                            }
                            None => unknown += 1,
                            _ => {}
                        }
                    }
                } else if call.function.name == "bash" {
                    if let Some(build) = &task.verify_build {
                        let command = args["command"].as_str().unwrap_or_default().trim();
                        let result = results.iter().take_while(|m| m.role == "tool")
                            .find(|m| m.tool_call_id.as_ref() == Some(&call.id));
                        let executed = result.and_then(|m| m.content.as_deref())
                            .and_then(|text| text.lines().find(|line| !line.starts_with("[Deshi] ")))
                            .is_some_and(|line| line.starts_with("exit ") || line.starts_with("(exit "));
                        if executed && (command == format!("python3 {build}") || command == format!("python3 ./{build}")) {
                            builds += 1;
                            if builds >= 2 && complete {
                                self.worker_rerun_success = result.and_then(|m| m.status).map(|status| status.ok());
                            }
                        } else {
                            opaque_shell = true;
                        }
                    }
                }
                calls += 1;
            }
        }
        if task.verify_build.is_some() && complete {
            // Report only explicit build calls. Compound shell scripts are opaque.
            self.worker_build_rerun = if builds >= 2 { Some(true) } else if opaque_shell { None } else { Some(false) };
        }
        let counts = agent.edits;
        if !task.require_edit || counts.attempts != agent.edit_emitted { return; }
        let Some(target) = &task.edit_target else {
            self.edit_instruction_followed = Some(counts.changed > 0);
            return;
        };
        // Aggregate counts can prove attribution only when other paths and
        // missing arguments cannot account for all successful edits.
        self.edit_instruction_followed = if counts.changed == 0 {
            Some(false)
        } else if !complete {
            None
        } else if targets > counts.attempts - counts.changed {
            Some(true)
        } else if targets + unknown == 0 {
            Some(false)
        } else {
            None
        };
        if self.edit_instruction_followed == Some(true) && targets == 1 {
            self.edit_survived = replacement.and_then(|args| {
                let old = args["old_string"].as_str()?;
                let new = args["new_string"].as_str()?;
                let before = task.files.get(target)?;
                if old.is_empty() || old == new || before.matches(old).count() != 1 { return None; }
                let after = before.replacen(old, new, 1);
                match fs::read(root.join(target)) {
                    Ok(bytes) => Some(bytes == after.as_bytes()),
                    Err(e) if e.kind() == std::io::ErrorKind::NotFound => Some(false),
                    Err(_) => None,
                }
            });
        }
    }

    fn verify(&mut self, root: &Path, task: &EvalTask, file_passed: bool) -> Result<()> {
        self.file_passed = file_passed;
        if let Some(build) = &task.verify_build {
            let original = task.files.get(build).context("verify_build must name an initial fixture")?;
            let intact = fs::read(root.join(build)).is_ok_and(|bytes| bytes == original.as_bytes());
            self.build_unchanged = Some(intact);
            // Run the original source in isolation. Never run a worker replacement.
            self.repair_passed = Some(intact && file_passed && Command::new("python3")
                .args(["-I", "-S", "-c", original]).current_dir(root).output()?.status.success());
        }
        Ok(())
    }
}

fn write_fixture(root: &Path, relative_path: &str, content: &str) -> Result<()> {
    let path = Path::new(relative_path);
    anyhow::ensure!(
        !path.as_os_str().is_empty()
            && path.components().all(|part| matches!(part, Component::Normal(_))),
        "Invalid eval fixture path: {relative_path}"
    );
    let destination = root.join(path);
    let parent = destination.parent().expect("fixture has a parent");
    for ancestor in parent.ancestors().take_while(|path| *path != root) {
        anyhow::ensure!(
            !ancestor.is_symlink(),
            "Eval fixture parent is a symlink: {relative_path}"
        );
    }
    fs::create_dir_all(parent)?;
    let mut fixture = tempfile::NamedTempFile::new_in(parent)?;
    fixture.write_all(content.as_bytes())?;
    // Replace the directory entry without opening an existing destination.
    fixture.persist(destination)?;
    Ok(())
}

/// Executes a reproducible coding benchmark suite against a live Runner or vLLM server.
pub async fn run_eval_suite(
    base_cli: &Cli,
    suite_path: &Path,
    out_path: Option<&Path>,
) -> Result<EvalReport> {
    let raw = fs::read_to_string(suite_path)
        .with_context(|| format!("Failed to read eval suite {}", suite_path.display()))?;
    let suite: EvalSuite = serde_json::from_str(&raw)
        .with_context(|| format!("Invalid eval suite JSON in {}", suite_path.display()))?;

    let theme = Theme::new(base_cli.color_enabled());
    println!(
        "{} {} ({} tasks) against {}",
        theme.bold("deshi eval:"),
        theme.cyan(&suite.name),
        suite.tasks.len(),
        theme.dim(&base_cli.base_url)
    );

    let mut results = Vec::with_capacity(suite.tasks.len());
    let mut detected_model = base_cli.model.clone().unwrap_or_default();

    for task in &suite.tasks {
        let workspace = tempfile::Builder::new().prefix("dojo-eval-").tempdir()?;
        let work_root = workspace.path();
        for (rel, content) in &task.files {
            write_fixture(work_root, rel, content)?;
        }

        let mut task_cli = base_cli.clone();
        task_cli.cwd = Some(work_root.to_path_buf());
        task_cli.print_mode = true;
        task_cli.no_session = true;
        task_cli.permission_mode = Some(PermissionMode::Auto);
        task_cli.skip_permissions = true;
        task_cli.thinking_display = Some(ThinkingDisplay::Hidden);
        task_cli.no_context_files = true;
        if let Some(ms) = task.max_steps {
            task_cli.max_steps = Some(ms);
        }

        println!("\n{} {}", theme.bold("▶ task"), theme.cyan(&task.id));
        let t0 = Instant::now();
        let mut run_error = None;
        let mut metrics = crate::telemetry::SessionMetrics::default();
        let mut evidence = Evidence::default();
        let mut edits = None;
        let mut edit_emitted = None;
        let mut main_rounds = 0;
        let mut compactions = 0;
        let mut inconclusive = false;
        let mut stop_reason = None;

        match Agent::from_cli(&task_cli).await {
            Ok(mut agent) => {
                if detected_model.is_empty() {
                    detected_model = agent.model.clone();
                }
                if let Err(e) = agent.run_prompt(&task.prompt).await {
                    run_error = Some(e.to_string());
                }
                main_rounds = agent.main_rounds;
                compactions = agent.compactions;
                stop_reason = agent.stop_reason.clone();
                if agent.last_turn_cancelled {
                    stop_reason.get_or_insert_with(|| "cancelled".into());
                }
                if let Some(path) = &task.require_compaction_before_write {
                    inconclusive = !agent.writes_after_compaction.contains(&agent.cwd.join(path));
                }
                agent.shutdown().await;
                evidence.observe(&agent, task, work_root);
                metrics = agent.metrics;
                edit_emitted = Some(agent.edit_emitted);
                if agent.edits.attempts == agent.edit_emitted {
                    edits = Some(agent.edits);
                }
            }
            Err(e) => {
                run_error = Some(e.to_string());
            }
        }

        for (rel, content) in &task.verify_files {
            write_fixture(work_root, rel, content)?;
        }

        let verify = Command::new("sh")
            .arg("-c")
            .arg(&task.verify_command)
            .current_dir(work_root)
            .output();

        let (verify_exit, verify_output) = match verify {
            Ok(out) => {
                let code = out.status.code().unwrap_or(-1);
                let combined = format!(
                    "{}{}",
                    String::from_utf8_lossy(&out.stdout),
                    String::from_utf8_lossy(&out.stderr)
                );
                (code, combined.trim().to_string())
            }
            Err(e) => (-1, format!("verify spawn error: {e}")),
        };

        evidence.verify(work_root, task, verify_exit == 0)?;
        let edit_failures = edits.map(|e| e.failures());
        if run_error.is_none() {
            run_error = if let Some(reason) = &stop_reason {
                Some(format!("Stopped: {reason}"))
            } else if main_rounds < task.min_steps || task.max_steps.is_some_and(|n| main_rounds > n) {
                Some(format!("Main round count outside task limits: {main_rounds}"))
            } else if task.max_edit_failures.is_some_and(|n| edit_failures.is_none_or(|v| v > n)) {
                Some(edit_failures.map_or_else(|| "Missing edit outcome".into(), |n| format!("Too many failed edits: {n}")))
            } else if inconclusive {
                Some("Inconclusive: no applied compaction before the required write".into())
            } else { None };
        }
        let passed = run_error.is_none() && verify_exit == 0;
        let wall_seconds = t0.elapsed().as_secs_f64();
        let badge = if inconclusive {
            theme.yellow("INCONCLUSIVE")
        } else if passed {
            theme.green("PASS")
        } else {
            theme.red("FAIL")
        };
        println!(
            "  [{badge}] {}  ·  {:.1} tok/s  ·  {} turns  ·  cache {:.0}%  ·  {:.1}s",
            task.id,
            metrics.avg_decode_tok_s(),
            metrics.turns,
            metrics.cache_hit_pct(),
            wall_seconds
        );

        results.push(EvalTaskResult {
            id: task.id.clone(),
            passed,
            verify_exit,
            verify_output,
            turns: metrics.turns,
            main_rounds,
            compactions,
            inconclusive,
            stop_reason,
            tool_calls: metrics.tool_calls,
            edit_failures,
            edits,
            edit_emitted,
            evidence,
            prompt_tokens: metrics.prompt_tokens,
            cached_tokens: metrics.cached_tokens,
            cache_hit_pct: metrics.cache_hit_pct(),
            reasoning_tokens: metrics.reasoning_tokens,
            visible_tokens: metrics.visible_tokens(),
            avg_decode_tok_s: metrics.avg_decode_tok_s(),
            avg_prefill_tok_s: metrics.avg_prefill_tok_s(),
            loop_guard_interventions: metrics.loop_guard_interventions,
            closure_events: metrics.closure_events,
            wall_seconds,
            error: run_error,
        });
    }

    let total_tasks = results.len();
    let passed_tasks = results.iter().filter(|r| r.passed).count();
    let pass_rate_pct = if total_tasks > 0 {
        (passed_tasks as f64 / total_tasks as f64) * 100.0
    } else {
        0.0
    };
    let sum_prompt: u64 = results.iter().map(|r| r.prompt_tokens).sum();
    let sum_cached: u64 = results.iter().map(|r| r.cached_tokens).sum();
    let sum_reasoning: u64 = results.iter().map(|r| r.reasoning_tokens).sum();
    let sum_visible: u64 = results.iter().map(|r| r.visible_tokens).sum();
    let total_edit_failures: Option<u64> = results.iter().map(|r| r.edit_failures).sum();
    let overall_cache_hit_pct = if sum_prompt > 0 {
        (sum_cached as f64 / sum_prompt as f64) * 100.0
    } else {
        0.0
    };
    let avg_decode_tok_s = if !results.is_empty() {
        results.iter().map(|r| r.avg_decode_tok_s).sum::<f64>() / results.len() as f64
    } else {
        0.0
    };

    let report = EvalReport {
        suite: suite.name,
        timestamp: Utc::now(),
        base_url: base_cli.base_url.clone(),
        model: detected_model,
        total_tasks,
        passed_tasks,
        pass_rate_pct,
        avg_decode_tok_s,
        overall_cache_hit_pct,
        total_tokens: sum_prompt + sum_reasoning + sum_visible,
        total_reasoning_tokens: sum_reasoning,
        total_edit_failures,
        results,
    };

    println!("\n{}", theme.bold("── Eval Summary ────────────────────────────────────────────────"));
    println!("  model:         {}", theme.cyan(&report.model));
    println!(
        "  passed:        {}/{} ({:.0}%)",
        report.passed_tasks, report.total_tasks, report.pass_rate_pct
    );
    println!("  avg decode:    {:.1} tok/s", report.avg_decode_tok_s);
    println!("  cache hit:     {:.0}%", report.overall_cache_hit_pct);
    println!(
        "  tokens:        {} total ({} thinking)",
        report.total_tokens, report.total_reasoning_tokens
    );
    println!("  edit retries:  {}", report.total_edit_failures.map_or_else(|| "unknown".into(), |n| n.to_string()));
    println!("{}", theme.dim("────────────────────────────────────────────────────────────────"));

    if let Some(path) = out_path {
        let json = serde_json::to_string_pretty(&report)?;
        fs::write(path, json)?;
        println!("{}", theme.dim(&format!("Saved report to {}", path.display())));
    }

    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fixtures_stay_in_the_eval_workspace() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("workspace");
        fs::create_dir(&root).unwrap();
        let outside = temp.path().join("outside.txt");
        fs::write(&outside, "unchanged").unwrap();

        assert!(write_fixture(&root, "../outside.txt", "invalid").is_err());
        assert!(write_fixture(&root, outside.to_str().unwrap(), "invalid").is_err());
        write_fixture(&root, "pkg/test.txt", "original fixture").unwrap();
        write_fixture(&root, "pkg/test.txt", "verified fixture").unwrap();
        assert_eq!(
            fs::read_to_string(root.join("pkg/test.txt")).unwrap(),
            "verified fixture"
        );
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(temp.path(), root.join("redirect")).unwrap();
            assert!(write_fixture(&root, "redirect/outside.txt", "invalid").is_err());
            std::os::unix::fs::symlink(&outside, root.join("final.txt")).unwrap();
            write_fixture(&root, "final.txt", "local fixture").unwrap();
            assert_eq!(fs::read_to_string(root.join("final.txt")).unwrap(), "local fixture");
        }
        assert_eq!(fs::read_to_string(outside).unwrap(), "unchanged");
    }
}
