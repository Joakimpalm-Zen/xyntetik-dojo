use crate::events::ToolStatus;
use crate::jobs::{ShellProcessGroup, shell_process};
use crate::spill::OutputCapture;
use crate::tools::{MAX_BASH_LIVE_LINES, ToolLimits, ToolOutcome, bash_timeout_secs};
use crate::ui::Theme;
use anyhow::{Context, Result, anyhow, bail};
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::process::{Child, ChildStdin, ChildStdout};
use uuid::Uuid;

#[derive(Default)]
pub(crate) struct PersistentShell {
    process: Option<ShellProcess>,
}

impl PersistentShell {
    pub(crate) fn cwd(&self) -> Option<&Path> {
        self.process.as_ref().map(|process| process.cwd.as_path())
    }

    pub(crate) fn reset(&mut self) {
        self.process = None;
    }

    pub(crate) async fn execute(
        &mut self,
        cwd: &Path,
        args: &Value,
        theme: Theme,
        stream_live: bool,
        limits: ToolLimits,
        spill: Option<&Path>,
    ) -> ToolOutcome {
        let result = self.run(cwd, args, theme, stream_live, limits, spill).await;
        result.unwrap_or_else(|error| ToolOutcome {
            status: ToolStatus::Failed,
            output: format!("Persistent shell: {error:#}"),
            ui_summary: error.to_string(),
            diff_preview: None,
        })
    }

    async fn run(
        &mut self,
        cwd: &Path,
        args: &Value,
        theme: Theme,
        stream_live: bool,
        limits: ToolLimits,
        spill: Option<&Path>,
    ) -> Result<ToolOutcome> {
        let script = args
            .get("command")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("missing 'command'"))?;
        let seconds = bash_timeout_secs(args);
        let mut output = OutputCapture::new(spill, limits.bash_head_bytes, limits.bash_tail_bytes);
        let mut live_lines = 0;
        // Hold ownership across the await. Dropping this future on Stop kills the group
        // rather than returning an indeterminate shell and unread output to the session.
        let mut process = match self.process.take() {
            Some(process) => process,
            None => ShellProcess::spawn(cwd)?,
        };
        let result = tokio::select! {
            result = tokio::time::timeout(Duration::from_secs(seconds), process.run(script, |text| {
                output.append(text);
                if stream_live {
                    for line in text.lines() {
                        if live_lines == MAX_BASH_LIVE_LINES {
                            println!("  {}", theme.dim("│ … (streaming output truncated in view)"));
                        } else if live_lines < MAX_BASH_LIVE_LINES {
                            println!("  {}", theme.dim(&format!("│ {line}")));
                        } else {
                            break;
                        }
                        live_lines += 1;
                    }
                }
            })) => match result {
                Ok(result) => result,
                Err(_) => Err(anyhow!("Command timed out after {seconds}s.")),
            },
            signal = tokio::signal::ctrl_c() => match signal {
                Ok(()) => Err(anyhow!("Command cancelled.")),
                Err(error) => Err(error.into()),
            },
        };
        if result.is_err() && !process.reading_status {
            output.append(&String::from_utf8_lossy(&process.pending));
        }
        let output = output.finish();
        let (status, summary) = match result {
            Ok(code) => {
                self.process = Some(process);
                (ToolStatus::completed(code == 0), format!("exit {code}"))
            }
            Err(error) => {
                process.stop().await;
                (ToolStatus::Interrupted, format!("{error} Persistent shell reset."))
            }
        };
        let output = if output.is_empty() {
            summary.clone()
        } else {
            format!("{summary}\n{output}")
        };
        Ok(ToolOutcome {
            status,
            output,
            ui_summary: summary,
            diff_preview: None,
        })
    }
}

struct ShellProcess {
    group: ShellProcessGroup,
    child: Child,
    input: ChildStdin,
    stdout: ChildStdout,
    pending: Vec<u8>,
    cwd: PathBuf,
    first_command: bool,
    reading_status: bool,
}

impl ShellProcess {
    fn spawn(cwd: &Path) -> Result<Self> {
        let mut child = shell_process(cwd)
            .arg("-s")
            .stdin(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .context("Could not start shell")?;
        Ok(Self {
            group: ShellProcessGroup::new(&child),
            input: child.stdin.take().expect("piped stdin"),
            stdout: child.stdout.take().expect("piped stdout"),
            child,
            pending: Vec::new(),
            cwd: cwd.to_path_buf(),
            first_command: true,
            reading_status: false,
        })
    }

    async fn stop(mut self) {
        drop(self.group);
        let _ = self.child.start_kill();
        let _ = self.child.wait().await;
    }

    async fn run(&mut self, script: &str, mut emit: impl FnMut(&str)) -> Result<i32> {
        self.reading_status = false;
        let id = Uuid::new_v4().simple();
        let delimiter = format!("\0deshi-shell-{id}\0");
        let setup = if std::mem::take(&mut self.first_command) {
            // In POSIX mode macOS bash exits on errors in special builtins.
            // Non-interactive bash needs explicit alias expansion outside it.
            "exec 9>&1 2>&1\nif [ -n \"${BASH_VERSION-}\" ]; then set +o posix; shopt -s expand_aliases; fi\nalias exit=return\n"
        } else {
            ""
        };
        let script = script.replace('\'', "'\"'\"'");
        // A sourced script gives exit (aliased to return) a return target
        // without function scope hiding bash declarations. Keep the script
        // on its own descriptor so commands still read from /dev/null.
        let command = format!(
            "{setup}command . /dev/fd/8 8<<'DESHI_{id}' </dev/null\ncommand eval '{script}'\nDESHI_{id}\ncommand printf '\\000%s\\000%d\\000%s\\000' 'deshi-shell-{id}' \"$?\" \"$(command pwd -P)\" >&9\n"
        );
        self.input
            .write_all(command.as_bytes())
            .await
            .context("Could not write shell command")?;
        self.input.flush().await?;

        loop {
            let marker = delimiter.as_bytes();
            if let Some(position) = self
                .pending
                .windows(marker.len())
                .position(|window| window == marker)
            {
                emit(&String::from_utf8_lossy(&self.pending[..position]));
                self.pending.drain(..position + marker.len());
                self.reading_status = true;
                break;
            }
            let max_suffix = self.pending.len().min(marker.len() - 1);
            let held = (1..=max_suffix)
                .rev()
                .find(|&len| self.pending.ends_with(&marker[..len]))
                .unwrap_or(0);
            let flush = complete_utf8_prefix(&self.pending[..self.pending.len() - held]);
            if flush > 0 {
                emit(&String::from_utf8_lossy(&self.pending[..flush]));
                self.pending.drain(..flush);
            }
            if self.read_more().await? == 0 {
                bail!("Shell exited before reporting command status.");
            }
        }

        let code = self.take_field(16).await?;
        let code: i32 = std::str::from_utf8(&code)?
            .parse()
            .context("Invalid shell exit status")?;
        let directory = self.take_field(64 * 1024).await?;
        #[cfg(unix)]
        let cwd = {
            use std::os::unix::ffi::OsStringExt;
            PathBuf::from(std::ffi::OsString::from_vec(directory))
        };
        #[cfg(not(unix))]
        let cwd = PathBuf::from(String::from_utf8(directory)?);
        if cwd.is_absolute() {
            self.cwd = cwd;
        }
        Ok(code)
    }

    async fn read_more(&mut self) -> Result<usize> {
        let mut buffer = [0; 4096];
        let count = self
            .stdout
            .read(&mut buffer)
            .await
            .context("Could not read shell output")?;
        self.pending.extend_from_slice(&buffer[..count]);
        Ok(count)
    }

    async fn take_field(&mut self, max_bytes: usize) -> Result<Vec<u8>> {
        loop {
            if let Some(end) = self.pending.iter().position(|&byte| byte == 0) {
                if end > max_bytes {
                    bail!("Shell status field exceeded {max_bytes} bytes");
                }
                let field = self.pending[..end].to_vec();
                self.pending.drain(..=end);
                return Ok(field);
            }
            if self.pending.len() > max_bytes || self.read_more().await? == 0 {
                bail!("Shell exited with an incomplete status frame");
            }
        }
    }
}

pub(crate) fn complete_utf8_prefix(bytes: &[u8]) -> usize {
    let len = bytes.len();
    (len.saturating_sub(3)..len)
        .find(|&index| {
            std::str::from_utf8(&bytes[index..])
                .is_err_and(|error| error.valid_up_to() == 0 && error.error_len().is_none())
        })
        .unwrap_or(len)
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use serde_json::json;

    async fn run(shell: &mut PersistentShell, cwd: &Path, command: &str) -> ToolOutcome {
        shell
            .execute(
                cwd,
                &json!({ "command": command, "timeout_secs": 2 }),
                Theme::new(false),
                false,
                ToolLimits::default(),
                None,
            )
            .await
    }

    #[tokio::test]
    async fn persists_cwd_environment_and_status_across_calls() {
        let dir = tempfile::tempdir().unwrap();
        let sub = dir.path().join("child dir");
        std::fs::create_dir(&sub).unwrap();
        let mut shell = PersistentShell::default();
        let first = run(
            &mut shell,
            dir.path(),
            "cd 'child dir'; export DESHI_TEST_VALUE='some value'; false",
        )
        .await;
        assert!(!first.status.ok());
        assert!(first.output.starts_with("exit 1"), "{}", first.output);
        assert_eq!(shell.cwd(), Some(sub.canonicalize().unwrap().as_path()));
        let second = run(
            &mut shell,
            dir.path(),
            "printf '%s' \"$DESHI_TEST_VALUE\"; printf ' stderr' >&2",
        )
        .await;
        assert!(second.status.ok());
        assert_eq!(second.output, "exit 0\nsome value stderr");
        let stdin = run(&mut shell, dir.path(), "read unexpected").await;
        assert_eq!(stdin.output, "exit 1");
        shell.reset();
        assert_eq!(shell.cwd(), None);
    }

    #[tokio::test]
    async fn exit_preserves_prior_state_and_status() {
        let dir = tempfile::tempdir().unwrap();
        let mut shell = PersistentShell::default();
        let root = dir.path();
        assert!(run(&mut shell, root, "mkdir sub && cd sub && export MARK=retained").await.status.ok());
        for code in [3, 0] {
            let result = run(&mut shell, root, &format!("echo a; exit {code}; echo unreachable")).await;
            assert_eq!(result.output, format!("exit {code}\na\n"));
            let state = run(&mut shell, root, "pwd; echo $MARK").await;
            assert!(state.output.ends_with("/sub\nretained\n"));
        }
    }

    #[tokio::test]
    async fn shell_errors_preserve_directory_and_exports() {
        let dir = tempfile::tempdir().unwrap();
        let sub = dir.path().join("child dir");
        std::fs::create_dir(&sub).unwrap();
        let mut shell = PersistentShell::default();
        assert!(
            run(
                &mut shell,
                dir.path(),
                "cd 'child dir'; export DESHI_TEST_VALUE=retained"
            )
            .await
            .status.ok()
        );

        for script in ["if then", ". ./missing-venv/bin/activate"] {
            let failed = run(&mut shell, dir.path(), script).await;
            assert!(!failed.status.ok());
            assert!(failed.output.starts_with("exit "), "{}", failed.output);
            assert_eq!(shell.cwd(), Some(sub.canonicalize().unwrap().as_path()));
            let check = run(&mut shell, dir.path(), "printf '%s' \"$DESHI_TEST_VALUE\"").await;
            assert_eq!(check.output, "exit 0\nretained");
        }
    }

    #[tokio::test]
    async fn dropped_command_kills_descendants_and_discards_shell() {
        let dir = tempfile::tempdir().unwrap();
        let mut shell = PersistentShell::default();
        let waiting = async {
            while !dir.path().join("started").exists() {
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        };
        let args = json!({
            "command": "touch started; (sleep 1; touch survived) & wait",
            "timeout_secs": 30
        });
        tokio::time::timeout(Duration::from_secs(2), async {
            tokio::select! {
                _ = waiting => {}
                outcome = shell.execute(dir.path(), &args, Theme::new(false), false, ToolLimits::default(), None) => {
                    panic!("command unexpectedly finished: {}", outcome.output);
                }
            }
        }).await.unwrap();
        assert!(shell.cwd().is_none());
        tokio::time::sleep(Duration::from_millis(1100)).await;
        assert!(!dir.path().join("survived").exists());
    }

    #[tokio::test]
    async fn redirected_stdout_does_not_hide_command_status() {
        let dir = tempfile::tempdir().unwrap();
        let mut shell = PersistentShell::default();
        let result = run(&mut shell, dir.path(), "exec >log; printf first; false").await;
        assert_eq!(result.output, "exit 1");
        assert!(run(&mut shell, dir.path(), "printf second").await.status.ok());
        assert_eq!(
            std::fs::read_to_string(dir.path().join("log")).unwrap(),
            "firstsecond"
        );
    }

    #[tokio::test]
    async fn timeout_keeps_output_kills_descendants_and_resets_state() {
        let dir = tempfile::tempdir().unwrap();
        let mut shell = PersistentShell::default();
        let result = shell.execute(
            dir.path(), &json!({ "command": "export OLD=old; printf before; (sleep 2; touch survived) & wait", "timeout_secs": 1 }),
            Theme::new(false), false, ToolLimits::default(), None,
        ).await;
        assert_eq!(result.status, ToolStatus::Interrupted);
        assert!(
            result.output.contains("timed out") && result.output.contains("before"),
            "{}",
            result.output
        );
        assert!(shell.cwd().is_none());
        let next = run(&mut shell, dir.path(), "printf '%s' \"${OLD-unset}\"").await;
        assert_eq!(next.output, "exit 0\nunset");
        tokio::time::sleep(Duration::from_millis(1100)).await;
        assert!(!dir.path().join("survived").exists());
    }
}
