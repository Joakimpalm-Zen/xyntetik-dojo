use crate::events::ToolStatus;
use crate::tools::{ToolLimits, ToolOutcome, truncate_head_tail};
use anyhow::{Context, Result, anyhow};
use serde_json::Value;
use std::collections::{BTreeMap, VecDeque};
use std::path::Path;
use std::process::Stdio;
use std::sync::{Arc, Mutex};
use tokio::io::AsyncReadExt;
use tokio::process::{Child, Command};
use tokio::sync::oneshot;
use tokio::task::JoinHandle;

pub(crate) const JOB_POLL: &str = "job_poll";
pub(crate) const JOB_STOP: &str = "job_stop";

const MAX_JOBS: usize = 16;
const MAX_PENDING_OUTPUT: usize = 32 * 1024;

#[derive(Default)]
pub(crate) struct ShellJobs {
    next_id: u64,
    jobs: BTreeMap<u64, Job>,
}

struct Job {
    state: Arc<Mutex<JobState>>,
    stop: Option<oneshot::Sender<()>>,
    worker: Option<JoinHandle<()>>,
}

#[derive(Default)]
struct JobState {
    output: VecDeque<u8>,
    discarded: usize,
    completion: Option<String>,
}

impl JobState {
    fn append(&mut self, bytes: &[u8]) {
        let discard = (self.output.len() + bytes.len()).saturating_sub(MAX_PENDING_OUTPUT);
        self.output.drain(..discard);
        self.discarded = self.discarded.saturating_add(discard);
        self.output.extend(bytes);
    }

    fn take_output(&mut self) -> String {
        let bytes = self.output.make_contiguous();
        // Keep a partial UTF-8 suffix for the next poll while the job can still write.
        let end = match std::str::from_utf8(bytes) {
            Err(error) if self.completion.is_none() && error.error_len().is_none() => {
                error.valid_up_to()
            }
            _ => bytes.len(),
        };
        let text = String::from_utf8_lossy(&bytes[..end]).into_owned();
        self.output.drain(..end);
        let discarded = std::mem::take(&mut self.discarded);
        if discarded == 0 {
            text
        } else {
            format!("[{discarded} bytes of older output discarded]\n{text}")
        }
    }
}

impl ShellJobs {
    pub(crate) fn handles(name: &str, args: &Value) -> bool {
        matches!(name, JOB_POLL | JOB_STOP)
            || (name == "bash" && args.get("background").and_then(Value::as_bool) == Some(true))
    }

    pub(crate) async fn execute(
        &mut self,
        cwd: &Path,
        name: &str,
        args: &Value,
        limits: ToolLimits,
    ) -> ToolOutcome {
        let result = self.execute_inner(cwd, name, args, limits).await;
        match result {
            Ok((output, summary)) => ToolOutcome {
                status: ToolStatus::Success,
                output,
                ui_summary: summary,
                diff_preview: None,
            },
            Err(error) => ToolOutcome {
                status: ToolStatus::Failed,
                output: error.to_string(),
                ui_summary: error.to_string(),
                diff_preview: None,
            },
        }
    }

    async fn execute_inner(
        &mut self,
        cwd: &Path,
        name: &str,
        args: &Value,
        limits: ToolLimits,
    ) -> Result<(String, String)> {
        if name == "bash" {
            let command = args
                .get("command")
                .and_then(Value::as_str)
                .ok_or_else(|| anyhow!("missing 'command'"))?;
            let id = self.start(cwd, command)?;
            return Ok((
                format!("Started background job {id}. Use job_poll or job_stop with job_id {id}."),
                format!("started job {id}"),
            ));
        }
        let id = args
            .get("job_id")
            .and_then(Value::as_u64)
            .ok_or_else(|| anyhow!("missing or invalid 'job_id'"))?;
        match name {
            JOB_POLL => {
                let (output, completion) = self.poll(id)?;
                let output =
                    truncate_head_tail(&output, limits.bash_head_bytes, limits.bash_tail_bytes);
                let status = completion.as_deref().unwrap_or("Running.");
                let text = if output.is_empty() {
                    format!("Job {id}: {status} No new output.")
                } else {
                    format!("Job {id}: {status}\n{output}")
                };
                Ok((text, format!("job {id}: {status}")))
            }
            JOB_STOP => {
                self.stop(id).await?;
                Ok((
                    format!(
                        "Job {id} is no longer running. Use job_poll for its final status and output."
                    ),
                    format!("job {id} stopped"),
                ))
            }
            _ => Err(anyhow!("Unknown background job tool '{name}'")),
        }
    }

    pub(crate) fn start(&mut self, cwd: &Path, script: &str) -> Result<u64> {
        if self.jobs.len() >= MAX_JOBS {
            return Err(anyhow!(
                "Too many background jobs. Poll completed jobs to collect their final output."
            ));
        }
        let child = shell_command(cwd, script)
            .spawn()
            .context("Failed to start background shell")?;
        let group = ShellProcessGroup::new(&child);
        self.next_id += 1;
        let id = self.next_id;
        let state = Arc::new(Mutex::new(JobState::default()));
        let (stop, stop_rx) = oneshot::channel();
        let worker = tokio::spawn(run_job(child, group, state.clone(), stop_rx));
        self.jobs.insert(
            id,
            Job {
                state,
                stop: Some(stop),
                worker: Some(worker),
            },
        );
        Ok(id)
    }

    pub(crate) fn running_ids(&self) -> impl Iterator<Item = u64> + '_ {
        self.jobs.iter().filter_map(|(&id, job)| {
            job.state
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .completion
                .is_none()
                .then_some(id)
        })
    }

    pub(crate) fn poll(&mut self, id: u64) -> Result<(String, Option<String>)> {
        let job = self
            .jobs
            .get(&id)
            .ok_or_else(|| anyhow!("Unknown background job {id}"))?;
        let (output, completion) = {
            let mut state = job.state.lock().unwrap_or_else(|e| e.into_inner());
            (state.take_output(), state.completion.clone())
        };
        if completion.is_some() {
            self.jobs.remove(&id);
        }
        Ok((output, completion))
    }

    pub(crate) async fn stop(&mut self, id: u64) -> Result<()> {
        let job = self
            .jobs
            .get_mut(&id)
            .ok_or_else(|| anyhow!("Unknown background job {id}"))?;
        if let Some(stop) = job.stop.take() {
            let _ = stop.send(());
        }
        if let Some(worker) = &mut job.worker {
            let result = worker.await;
            job.worker = None;
            result.context("Background shell worker failed")?;
        }
        Ok(())
    }

    pub(crate) async fn shutdown(&mut self) {
        for job in self.jobs.values_mut() {
            if let Some(stop) = job.stop.take() {
                let _ = stop.send(());
            }
        }
        for (_, job) in std::mem::take(&mut self.jobs) {
            if let Some(worker) = job.worker {
                let _ = worker.await;
            }
        }
    }
}

pub(crate) fn shell_command(cwd: &Path, script: &str) -> Command {
    let mut command = shell_process(cwd);
    command.arg("-c").arg(script);
    command
}

/// Set for every process a tool starts: a Deshi started there sends no lifecycle hooks of its own.
pub const CHILD_MARK: &str = "DOJO_DESHI_CHILD";

/// What a command that a tool runs is given of this pane's Dojo identity. The pane's token, port and name stay, and so
/// do `BOCKA_*`, so the `dojo` command and Bocka work there as in the pane. The assignment, the Runner role and the
/// desktop's decision socket go: they belong to this Deshi alone. The mark tells a Deshi started there that it is a child (`DojoBus::as_tool_child`).
pub(crate) fn mark_tool_child(command: &mut Command) {
    command
        .env_remove("DOJO_ASSIGNMENT")
        .env_remove("DOJO_RUNNER_ROLE")
        .env_remove("DOJO_STUDIO")
        .env_remove(crate::decide::SOCKET_ENV)
        .env(CHILD_MARK, "1");
}

/// The shell every tool runs commands in: `bash`, the persistent shell, background jobs, goal checks and hooks.
pub(crate) fn shell_process(cwd: &Path) -> Command {
    let mut command = Command::new("sh");
    command
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    mark_tool_child(&mut command);
    #[cfg(unix)]
    command.process_group(0);
    command
}

pub(crate) struct ShellProcessGroup(Option<u32>);

impl ShellProcessGroup {
    pub(crate) fn new(child: &Child) -> Self {
        Self(child.id())
    }

    pub(crate) fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for ShellProcessGroup {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(pid) = self.0.take() {
            // The shell leads a group created specifically for this command.
            unsafe { libc::kill(-(pid as libc::pid_t), libc::SIGKILL) };
        }
    }
}

async fn run_job(
    mut child: Child,
    mut group: ShellProcessGroup,
    state: Arc<Mutex<JobState>>,
    mut stop: oneshot::Receiver<()>,
) {
    let mut stdout = child.stdout.take().expect("piped stdout");
    let mut stderr = child.stderr.take().expect("piped stderr");
    let mut stdout_buf = [0; 4096];
    let mut stderr_buf = [0; 4096];
    let mut stdout_open = true;
    let mut stderr_open = true;
    let completion = loop {
        let (read, buffer, open) = tokio::select! {
            _ = &mut stop => break Err("Stopped by user.".into()),
            result = child.wait(), if !stdout_open && !stderr_open => {
                break result.map_err(|error| error.to_string());
            }
            result = stdout.read(&mut stdout_buf), if stdout_open => {
                (result, &stdout_buf, &mut stdout_open)
            }
            result = stderr.read(&mut stderr_buf), if stderr_open => {
                (result, &stderr_buf, &mut stderr_open)
            }
        };
        match read {
            Ok(0) => *open = false,
            Ok(n) => state
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .append(&buffer[..n]),
            Err(error) => break Err(format!("Failed to read background shell output: {error}")),
        }
    };
    let summary = match completion {
        Ok(status) => {
            group.disarm();
            format!("Exited with {status}.")
        }
        Err(reason) => {
            drop(group);
            let _ = child.start_kill();
            let _ = child.wait().await;
            reason
        }
    };
    state.lock().unwrap_or_else(|e| e.into_inner()).completion = Some(summary);
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn output_is_bounded_and_polled_incrementally() {
        let mut state = JobState::default();
        for _ in 0..10 {
            state.append(&[b'a'; 4096]);
        }
        assert_eq!(state.output.len(), MAX_PENDING_OUTPUT);
        assert!(state.take_output().starts_with("[8192 bytes"));
        assert!(state.take_output().is_empty());

        state.append(&[0xc3]);
        assert!(state.take_output().is_empty());
        state.append(&[0xa9]);
        assert_eq!(state.take_output(), "é");
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn shutdown_after_stop_does_not_join_the_same_worker_twice() {
        let dir = tempfile::tempdir().unwrap();
        let mut jobs = ShellJobs::default();
        let id = jobs.start(dir.path(), "sleep 30").unwrap();
        jobs.stop(id).await.unwrap();
        jobs.shutdown().await;
    }

    #[tokio::test]
    #[cfg(unix)]
    async fn stop_kills_descendants_and_keeps_captured_output() {
        let dir = tempfile::tempdir().unwrap();
        let mut jobs = ShellJobs::default();
        let id = jobs
            .start(
                dir.path(),
                "printf 'ready\\n'; (sleep 1; touch survived) & wait",
            )
            .unwrap();
        assert_eq!(jobs.running_ids().collect::<Vec<_>>(), vec![id]);
        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                let (out, finished) = jobs.poll(id).unwrap();
                assert!(finished.is_none());
                if !out.is_empty() {
                    assert_eq!(out, "ready\n");
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .unwrap();
        jobs.stop(id).await.unwrap();
        assert_eq!(
            jobs.poll(id).unwrap().1.as_deref(),
            Some("Stopped by user.")
        );
        assert!(jobs.poll(id).is_err());
        tokio::time::sleep(Duration::from_millis(1100)).await;
        assert!(!dir.path().join("survived").exists());
    }

    #[test]
    fn every_tool_shell_is_marked_a_child_and_keeps_the_panes_token_and_plan() {
        let command = shell_process(Path::new("/"));
        let envs: Vec<_> = command.as_std().get_envs().map(|(k, v)| (k.to_owned(), v.map(|v| v.to_owned()))).collect();
        let set = |key: &str| envs.iter().find(|(k, _)| k == key).map(|(_, v)| v.clone());
        assert_eq!(set("DOJO_ASSIGNMENT"), Some(None), "removed");
        assert_eq!(set("DOJO_RUNNER_ROLE"), Some(None), "removed");
        assert_eq!(set(crate::decide::SOCKET_ENV), Some(None), "removed");
        assert_eq!(set(CHILD_MARK), Some(Some("1".into())));
        for kept in ["DOJO_TOKEN", "DOJO_PORT", "DOJO_PANE", "BOCKA_STORE", "BOCKA_ITEM", "BOCKA_ACTOR"] {
            assert_eq!(set(kept), None, "{kept} is inherited as it is");
        }
    }

    #[tokio::test]
    async fn a_command_sees_the_mark() {
        let out = shell_command(Path::new("/"), "printf '%s' \"$DOJO_DESHI_CHILD\"").output().await.unwrap();
        assert_eq!(String::from_utf8_lossy(&out.stdout), "1");
    }
}
