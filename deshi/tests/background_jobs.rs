#![cfg(unix)]

use clap::Parser;
use serde_json::{Value, json};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use xyntetik_deshi::{agent::Agent, config::Cli};

fn tool_call(index: usize, name: &str, args: Value) -> Value {
    json!({
        "index": index,
        "id": format!("{name}-{index}"),
        "type": "function",
        "function": { "name": name, "arguments": args.to_string() }
    })
}

fn reply(calls: Vec<Value>) -> Value {
    json!({ "choices": [{
        "delta": { "tool_calls": calls }, "finish_reason": "tool_calls"
    }] })
}

fn answer() -> Value {
    json!({ "choices": [{ "delta": { "content": "Done." }, "finish_reason": "stop" }] })
}

async fn mock_shell_runner(turns: Vec<Value>) -> (String, tokio::task::JoinHandle<()>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/v1", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let mut turns = turns.into_iter();
        loop {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            let header_end = loop {
                if let Some(i) = request.windows(4).position(|window| window == b"\r\n\r\n") {
                    break i + 4;
                }
                assert_ne!(socket.read_buf(&mut request).await.unwrap(), 0);
            };
            let headers = std::str::from_utf8(&request[..header_end]).unwrap();
            let first = headers.lines().next().unwrap().as_bytes().to_vec();
            let content_length = headers
                .lines()
                .filter_map(|line| line.split_once(':'))
                .find(|(name, _)| name.eq_ignore_ascii_case("content-length"))
                .map(|(_, value)| value.trim().parse::<usize>().unwrap())
                .unwrap_or(0);
            while request.len() < header_end + content_length {
                assert_ne!(socket.read_buf(&mut request).await.unwrap(), 0);
            }
            let (kind, body) = if first.starts_with(b"GET /v1/models") {
                (
                    "application/json",
                    json!({ "data": [{ "id": "test", "context_window": 32768, "max_tokens": 4096 }] }).to_string(),
                )
            } else if first.starts_with(b"POST /v1/chat/completions") {
                let payload = turns.next().unwrap_or_else(answer);
                (
                    "text/event-stream",
                    format!("data: {payload}\n\ndata: [DONE]\n\n"),
                )
            } else {
                ("application/json", "{}".into())
            };
            let response = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            socket.write_all(response.as_bytes()).await.unwrap();
        }
    });
    (url, server)
}

#[tokio::test]
async fn background_jobs_start_poll_and_stop_through_agent_dispatch() {
    let dir = tempfile::tempdir().unwrap();
    let (url, server) = mock_shell_runner(vec![
        reply(vec![tool_call(
            0,
            "bash",
            json!({
                "command": "printf 'ready\n'; touch ready; sleep 30",
                "background": true
            }),
        )]),
        answer(),
        reply(vec![
            tool_call(0, "job_poll", json!({ "job_id": 1 })),
            tool_call(1, "job_stop", json!({ "job_id": 1 })),
        ]),
    ])
    .await;
    let cli = Cli::parse_from([
        "deshi",
        "--url",
        &url,
        "--cwd",
        dir.path().to_str().unwrap(),
        "--no-mcp",
        "--no-skills",
        "--no-session",
        "--no-memory",
        "--no-color",
        "--permission-mode",
        "auto",
    ]);
    let mut agent = Agent::from_cli(&cli).await.unwrap();
    for name in ["job_poll", "job_stop"] {
        assert!(agent.tools.iter().any(|tool| tool.function.name == name));
    }

    tokio::time::timeout(Duration::from_secs(3), agent.run_prompt("Start the job"))
        .await
        .unwrap()
        .unwrap();
    assert!(agent.render_statusline().contains("jobs: 1"));
    tokio::time::timeout(Duration::from_secs(3), async {
        while !dir.path().join("ready").exists() {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();

    tokio::time::timeout(
        Duration::from_secs(3),
        agent.run_prompt("Poll and stop the job"),
    )
    .await
    .unwrap()
    .unwrap();
    assert!(!agent.render_statusline().contains("jobs:"));
    let outputs = agent
        .messages
        .iter()
        .filter(|msg| msg.role == "tool")
        .filter_map(|msg| msg.content.as_deref())
        .collect::<Vec<_>>();
    assert_eq!(outputs.len(), 3);
    assert!(outputs[0].contains("Started background job 1"));
    assert!(outputs[1].contains("ready"));
    assert!(outputs[2].contains("Job 1 is no longer running"));
    agent.shutdown().await;
    server.abort();
}

#[tokio::test]
async fn foreground_bash_keeps_shell_state_and_fresh_call_does_not_change_it() {
    let dir = tempfile::tempdir().unwrap();
    let subdir = dir.path().join("child dir");
    std::fs::create_dir(&subdir).unwrap();
    let (url, server) = mock_shell_runner(vec![
        reply(vec![tool_call(0, "bash", json!({
            "command": "cd 'child dir'; export DESHI_SESSION_MARK=retained"
        }))]),
        answer(),
        reply(vec![
            tool_call(1, "bash", json!({ "command": "printf '%s' \"$DESHI_SESSION_MARK\"; pwd" })),
            tool_call(2, "bash", json!({ "fresh": true, "command": "printf '%s' \"${DESHI_SESSION_MARK-unset}\"; pwd" })),
            tool_call(3, "bash", json!({ "command": "printf '%s' \"$DESHI_SESSION_MARK\"; pwd" })),
        ]),
        answer(),
        reply(vec![tool_call(4, "bash", json!({ "command": "printf '%s' \"${DESHI_SESSION_MARK-unset}\"; pwd" }))]),
    ]).await;
    let cli = Cli::parse_from([
        "deshi",
        "--url",
        &url,
        "--cwd",
        dir.path().to_str().unwrap(),
        "--no-mcp",
        "--no-skills",
        "--no-session",
        "--no-memory",
        "--no-color",
        "--permission-mode",
        "auto",
    ]);
    let mut agent = Agent::from_cli(&cli).await.unwrap();
    agent.run_prompt("Start the shell.").await.unwrap();
    assert!(agent.render_statusline().contains("shell cwd:"));
    agent
        .run_prompt("Check state and use a fresh shell.")
        .await
        .unwrap();

    let outputs = agent
        .messages
        .iter()
        .filter(|msg| msg.role == "tool")
        .filter_map(|msg| msg.content.as_deref())
        .collect::<Vec<_>>();
    assert_eq!(outputs.len(), 4);
    let absolute_sub = subdir.canonicalize().unwrap();
    assert!(outputs[1].contains(&format!("retained{}", absolute_sub.display())));
    assert!(outputs[2].contains(&format!(
        "unset{}",
        dir.path().canonicalize().unwrap().display()
    )));
    assert_eq!(outputs[1], outputs[3]);

    agent.start_new_session(None).await.unwrap();
    assert!(!agent.render_statusline().contains("shell cwd:"));
    agent.run_prompt("Check the reset shell.").await.unwrap();
    let output = agent
        .messages
        .iter()
        .find(|msg| msg.role == "tool")
        .unwrap()
        .content
        .as_deref()
        .unwrap();
    assert!(output.contains(&format!(
        "unset{}",
        dir.path().canonicalize().unwrap().display()
    )));
    agent.shutdown().await;
    server.abort();
}

#[tokio::test]
async fn total_round_guard_and_worker_profile_follow_model_changes() {
    use xyntetik_deshi::{composer::PinnedComposer, ui::Theme};
    let root = tempfile::tempdir().unwrap();
    let (url, server) = mock_shell_runner(vec![]).await;
    let cli = Cli::parse_from([
        "deshi", "--url", &url, "--cwd", root.path().to_str().unwrap(), "--no-mcp",
        "--no-skills", "--no-session", "--no-memory", "--no-color", "--no-approve",
    ]);
    let mut agent = Agent::from_cli(&cli).await.unwrap();
    let mut composer = PinnedComposer::new(Theme::new(false));
    assert_eq!(agent.max_steps, 32);
    agent.dispatch_interactive_slash(&mut composer, "/model Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix.gguf").await;
    agent.reload_resources().await;
    assert_eq!(agent.max_steps, 200);
    assert_eq!(agent.tools.len(), 4);
    assert!(!agent.messages[0].content.as_ref().unwrap().contains("outline"));
    agent.dispatch_interactive_slash(&mut composer, "/model test").await;
    assert_eq!(agent.max_steps, 32);
    assert!(agent.tools.len() > 4);
    agent.max_steps = 1;
    for _ in 0..9 {
        agent.queue_followup("continue".into());
    }
    agent.run_prompt("start").await.unwrap();
    assert!(agent.stop_reason.is_none());
    assert_eq!(agent.main_rounds, 8);
    assert_eq!(agent.queued_counts().1, 2);
    agent.shutdown().await;
    server.abort();
}

#[tokio::test]
async fn clear_and_in_process_resume_restore_shell_and_path_facts() {
    use xyntetik_deshi::{composer::PinnedComposer, ui::Theme};
    let root = tempfile::tempdir().unwrap();
    let sessions = tempfile::tempdir().unwrap();
    let pkg = root.path().join("pkg");
    std::fs::create_dir(&pkg).unwrap();
    let (url, server) = mock_shell_runner(vec![
        reply(vec![tool_call(0, "bash", json!({ "command": "cd pkg" }))]),
        answer(),
        answer(),
        reply(vec![tool_call(1, "bash", json!({ "command": "cd pkg" }))]),
        answer(),
        answer(),
        answer(),
    ])
    .await;
    let cli = Cli::parse_from([
        "deshi",
        "--url",
        &url,
        "--cwd",
        root.path().to_str().unwrap(),
        "--session-dir",
        sessions.path().to_str().unwrap(),
        "--no-mcp",
        "--no-skills",
        "--no-memory",
        "--no-color",
        "--permission-mode",
        "auto",
    ]);
    let mut agent = Agent::from_cli(&cli).await.unwrap();
    let first_id = agent.session.id.clone();
    agent.run_prompt("enter pkg").await.unwrap();
    assert!(agent.render_statusline().contains("shell cwd:"));
    let moved_tool = agent
        .messages
        .iter()
        .find(|m| m.role == "tool")
        .and_then(|m| m.content.as_deref())
        .unwrap();
    assert_eq!(moved_tool, "exit 0\n[shell cwd: pkg]");

    agent.start_new_session(None).await.unwrap();
    assert!(!agent.render_statusline().contains("shell cwd:"));
    agent.resume_session(&first_id).await.unwrap();
    assert!(!agent.render_statusline().contains("shell cwd:"));
    agent.run_prompt("after in-process resume").await.unwrap();
    let resumed_user = agent
        .messages
        .iter()
        .rev()
        .find(|m| m.role == "user")
        .and_then(|m| m.content.as_deref())
        .unwrap();
    assert!(resumed_user.contains("shell_cwd: .\n"));
    assert!(resumed_user.contains("File tools resolve relative paths from cwd"));

    agent.run_prompt("enter pkg again").await.unwrap();
    assert!(agent.render_statusline().contains("shell cwd:"));
    let mut composer = PinnedComposer::new(Theme::new(false));
    agent.dispatch_interactive_slash(&mut composer, "/clear").await;
    assert!(agent.render_statusline().contains("shell cwd:"));
    agent.run_prompt("after clear").await.unwrap();
    let cleared_user = agent.messages[1].content.as_deref().unwrap();
    assert!(cleared_user.contains("shell_cwd: pkg\n"));
    assert!(cleared_user.contains("paths:"));
    assert!(cleared_user.contains("File tools resolve relative paths from cwd"));

    agent.shutdown().await;
    server.abort();
}
