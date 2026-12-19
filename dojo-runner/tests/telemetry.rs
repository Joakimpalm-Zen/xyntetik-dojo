//! End-to-end socket and CLI tests for local Runner telemetry, `pane.use`, `turn.report`, `turns`, and `events`.
mod common;
use common::*;
use dojo_runner::client::Client;
use dojo_runner::contract::{Kind, Phase};
use dojo_runner::server;
use dojo_runner::supervisor::{Outside, Supervisor};
use dojo_runner::telemetry::{FieldReading, GpuDriverSample, HostProbe, HostSample, MeasurementState, parse_nvidia_smi_output};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::io::{BufRead, BufReader};
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

struct ServerGuard(Arc<Supervisor>);

impl Drop for ServerGuard {
    fn drop(&mut self) {
        let _ = self.0.shutdown(true);
        self.0.end();
    }
}

fn serve_in_background(h: &Home, outside: Outside) -> (Arc<Supervisor>, ServerGuard, Client) {
    guard::clear(h.dir.path());
    let only = server::only_one(&h.paths).unwrap().expect("free lock");
    let sup = Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside);
    let bg = sup.clone();
    let paths = h.paths.clone();
    std::thread::spawn(move || {
        let _ = server::serve(bg, &paths, only);
    });
    until("socket answers", Duration::from_secs(5), || Client::find(&h.paths).ok().flatten().is_some());
    let client = Client::find(&h.paths).unwrap().unwrap();
    let guard = ServerGuard(sup.clone());
    (sup, guard, client)
}

#[test]
fn socket_and_cli_cover_top_tool_protocol_pane_use_yield_compat_turns_and_events_follow() {
    let mut h = Home::new();
    h.limits.yield_quiet_interval = Duration::from_millis(80);
    h.limits.health_poll_starting = Duration::from_millis(40);
    h.limits.health_poll_serving = Duration::from_millis(80);
    h.limits.release_measure_poll = Duration::from_millis(40);
    h.limits.release_measure_limit = Duration::from_millis(200);

    h.profile("coder", json!({"tool_protocol": "qwen3_xml"}), json!({"slots": 2, "context": {"mode": "fixed", "tokens": 16384}}));
    h.profile("notools", json!({"tool_protocol": "none"}), json!({"slots": 1}));
    h.profile("plain", json!({}), json!({"slots": 1}));

    let mut outside = h.outside();
    outside.host = HostProbe::from_fn(|q| {
        let pid = q.pids.first().copied().unwrap_or(1);
        let gpu_csv = if q.full_gpu {
            "0, GPU-TEST, Mock RTX 16GB, 16384, 9216, 65, 40, 120.0, 180.0, 60"
        } else {
            "0, GPU-TEST, Mock RTX 16GB, 16384, 9216"
        };
        let apps = format!("GPU-TEST, {pid}, 8192");
        let cards = parse_nvidia_smi_output(gpu_csv, Some(&apps), q.full_gpu).unwrap();
        HostSample {
            at: "2026-12-18T13:00:00.000Z".into(),
            gpu: GpuDriverSample::Cards(cards),
            ram_total_bytes: FieldReading::Measured(64 * 1024 * 1024 * 1024),
            ram_available_bytes: FieldReading::Measured(40 * 1024 * 1024 * 1024),
            load_1m: FieldReading::Measured(0.75),
            cores: FieldReading::Measured(16),
            processes: BTreeMap::new(),
        }
    });

    let (sup, _guard, mut client) = serve_in_background(&h, outside);
    let coder = serving(&sup, "coder");
    let notools = serving(&sup, "notools");
    let plain = serving(&sup, "plain");

    // 1. `telemetry.get` and CLI `top` report `tool_protocol`: `"qwen3_xml"`, `"none"`, and `null` when absent.
    let top_all = client.ask("telemetry.get", json!({})).unwrap().unwrap();
    let find_tp = |id: &str| {
        top_all["telemetry"].as_array().unwrap().iter().find(|t| t["instance_id"].as_str() == Some(id)).unwrap()["tool_protocol"].clone()
    };
    assert_eq!(find_tp(&coder.instance_id), json!("qwen3_xml"));
    assert_eq!(find_tp(&notools.instance_id), json!("none"));
    assert_eq!(find_tp(&plain.instance_id), Value::Null);

    let cli_top = guard::command(h.dir.path(), DOJO_RUNNER).args(["top", "coder"]).output().unwrap();
    assert_eq!(cli_top.status.code(), Some(0));
    let cli_top_txt = String::from_utf8(cli_top.stdout).unwrap();
    assert!(cli_top_txt.contains("coder") && cli_top_txt.contains("0 of 2 slots busy"), "{cli_top_txt}");

    // Stop `notools` and `plain` so we focus on `coder`.
    done(&sup, &sup.stop(Kind::Stop, "notools", true, None).unwrap());
    done(&sup, &sup.stop(Kind::Stop, "plain", true, None).unwrap());

    // 2. `pane.use` on a dedicated connection registers `busy: true`, holds `instance.pause` in `waiting` phase
    //    (proving compatibility with Yield GPU draining!), and dropping that connection drops the pane and its open request!
    {
        let mut pane_conn = Client::find(&h.paths).unwrap().unwrap();
        pane_conn
            .ask(
                "pane.use",
                json!({
                    "pane_id": "pane-ephemeral",
                    "pane_name": "pi-ephemeral",
                    "harness": "pi",
                    "role": "primary",
                    "instance_id": "coder",
                    "busy": true
                }),
            )
            .unwrap()
            .unwrap();
        pane_conn
            .ask(
                "turn.report",
                json!({
                    "pane_id": "pane-ephemeral",
                    "request_id": "dojo-ephemeral-1",
                    "sent_at": "2026-12-18T13:00:01.000Z"
                }),
            )
            .unwrap()
            .unwrap();

        let pause_op = client.ask("instance.pause", json!({"instance_id": "coder"})).unwrap().unwrap();
        let pause_id = pause_op["operation_id"].as_str().unwrap().to_string();
        until("pause waits for pane.use busy pane", Duration::from_secs(3), || {
            let op = sup.operation(&pause_id, false).unwrap();
            op.phase == Phase::Waiting && op.waiting_for == vec!["pi-ephemeral".to_string()]
        });

        // Cancel the pause so `coder` keeps serving, then drop `pane_conn`: both the pane and its open request must disappear!
        client.ask("operation.cancel", json!({"operation_id": pause_id})).unwrap().unwrap();
    }
    until("dropped client clears pane and open request", Duration::from_secs(3), || {
        let t = client.ask("telemetry.get", json!({"instance_id": "coder"})).unwrap().unwrap();
        t["telemetry"][0]["open_requests"].as_array().unwrap().is_empty()
    });

    // 3. Register `pane-main`, verify unknown outer `turn.report` parameter is rejected while unknown inner
    //    `harness` and `runner_telemetry` fields are ignored, and check `turns` + `events` + `events --follow` CLI!
    client
        .ask(
            "pane.use",
            json!({
                "pane_id": "pane-main",
                "pane_name": "deshi-main",
                "harness": "deshi",
                "role": "primary",
                "instance_id": "coder",
                "busy": false
            }),
        )
        .unwrap()
        .unwrap();

    let bad_outer = client
        .ask(
            "turn.report",
            json!({
                "pane_id": "pane-main",
                "request_id": "dojo-main-bad",
                "unexpected_outer": 123
            }),
        )
        .unwrap()
        .unwrap_err();
    assert_eq!(bad_outer.code.word(), "invalid_request");

    client
        .ask(
            "turn.report",
            json!({
                "pane_id": "pane-main",
                "request_id": "dojo-main-0001",
                "run_id": "run-main",
                "session_id": "sess-main",
                "sent_at": "2026-12-18T13:01:00.000Z",
                "first_visible_at": "2026-12-18T13:01:00.500Z",
                "ended_at": "2026-12-18T13:01:02.000Z",
                "finish_reason": "stop",
                "usage": {"completion_tokens": 120},
                "harness": {"low_watermark_tokens": 7000, "extra_untracked_field": "ignored"},
                "runner_telemetry": {
                    "prompt_cached_tokens": 3000,
                    "prompt_eval_tokens": 500,
                    "generation_seconds": 1.5,
                    "generation_tok_s": 80.0,
                    "major_page_faults": 0,
                    "page_fault_counter": "major",
                    "prompt_reuse": "kv",
                    "timing": {
                        "queue_seconds": 0.01,
                        "tokenize_seconds": 0.01,
                        "device_wait_seconds": 0.01,
                        "prefill_seconds": 0.4,
                        "prefill_tokens": 500,
                        "prefill_tok_s": 1250.0,
                        "first_visible_seconds": 0.45
                    },
                    "reasoning_budget": {"max_tokens": 64, "tokens": 64, "forced_close": true},
                    "future_runner_field": {"nested": true}
                }
            }),
        )
        .unwrap()
        .unwrap();

    let turns_cli = guard::command(h.dir.path(), DOJO_RUNNER).args(["turns", "coder", "--json"]).output().unwrap();
    assert_eq!(turns_cli.status.code(), Some(0));
    let turns_doc: Value = serde_json::from_slice(&turns_cli.stdout).unwrap();
    assert_eq!(turns_doc["result"]["turns"][0]["request_id"], json!("dojo-main-0001"));
    assert_eq!(turns_doc["result"]["turns"][0]["prompt"]["reason_message"], json!("Reused up to the first difference"));
    assert_eq!(turns_doc["result"]["turns"][0]["decode"]["tokens"]["state"], json!(MeasurementState::Measured));

    let events_cli = guard::command(h.dir.path(), DOJO_RUNNER).args(["events", "coder"]).output().unwrap();
    assert_eq!(events_cli.status.code(), Some(0));
    let events_txt = String::from_utf8(events_cli.stdout).unwrap();
    assert!(events_txt.contains("budget_closed") && events_txt.contains("Reasoning reached its limit of 64 tokens"), "{events_txt}");

    // 4. `dojo-runner events coder --follow` streams existing and newly arriving events (`restarted` on restart)!
    let mut follow_child =
        guard::command(h.dir.path(), DOJO_RUNNER).args(["events", "coder", "--follow"]).stdout(Stdio::piped()).spawn().unwrap();
    let stdout = follow_child.stdout.take().unwrap();
    let (tx, rx) = std::sync::mpsc::channel::<String>();
    std::thread::spawn(move || {
        for line in BufReader::new(stdout).lines().map_while(Result::ok) {
            if tx.send(line).is_err() {
                break;
            }
        }
    });

    let first_line = rx.recv_timeout(Duration::from_secs(5)).expect("existing budget_closed event streamed");
    assert!(first_line.contains("budget_closed"), "{first_line}");

    done(&sup, &sup.stop(Kind::Restart, "coder", true, None).unwrap());
    let second_line = rx.recv_timeout(Duration::from_secs(5)).expect("live restarted event streamed");
    assert!(second_line.contains("restarted: Runner restarted"), "{second_line}");

    let _ = follow_child.kill();
    let _ = follow_child.wait();
    sup.shutdown(true).unwrap();
    sup.end();
}

/// Deshi emits these hooks and Dojo forwards each turn with the identity of the registered pane.
#[test]
fn the_two_deshi_reports_make_one_turn_on_the_registered_pane() {
    let h = Home::new();
    h.profile("coder", json!({}), json!({"slots": 1}));
    let (sup, _guard, mut client) = serve_in_background(&h, h.outside());
    let coder = serving(&sup, "coder");
    let pane = json!({
        "pane_id": "stable", "pane_name": "worker", "harness": "deshi",
        "role": "primary", "instance_id": coder.instance_id, "busy": true
    });
    client.ask("pane.use", pane.clone()).unwrap().unwrap();
    let sent: Value = serde_json::from_str(include_str!("../../Tests/contract/deshi-hooks/v1/runner-turn-sent.json")).unwrap();
    let ended: Value = serde_json::from_str(include_str!("../../Tests/contract/deshi-hooks/v1/runner-turn-ended.json")).unwrap();
    for hook in [&sent, &ended] {
        let mut turn = hook["turn"].clone();
        turn["pane_id"] = pane["pane_id"].clone();
        client.ask("turn.report", turn).unwrap().unwrap();
    }
    let list = client.ask("turn.list", json!({"instance_id": coder.instance_id})).unwrap().unwrap();
    let turns = list["turns"].as_array().unwrap();
    assert_eq!(turns.len(), 1);
    let turn = &turns[0];
    assert_eq!(turn["pane_name"], pane["pane_name"]);
    for key in ["request_id", "session_id", "run_id"] {
        assert_eq!(turn[key], sent["turn"][key]);
    }
    assert_eq!(turn["context"]["used_tokens"]["value"], 560);
    assert_eq!(turn["decode"]["tokens"]["value"], 48);
}
