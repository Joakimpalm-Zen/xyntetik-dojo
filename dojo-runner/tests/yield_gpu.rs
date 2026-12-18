//! Per-instance Yield GPU (`pause`), `cancel` and `resume`, tested with isolated stand-ins.
mod common;
use common::*;
use dojo_runner::client::Client;
use dojo_runner::contract::*;
use dojo_runner::supervisor::{MemoryProbe, MemoryReading, Outside, Supervisor};
use serde_json::{Value, json};
use std::net::TcpStream;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering::SeqCst};
use std::time::{Duration, Instant};

const S5: Duration = Duration::from_secs(5);

fn fast_yield_home() -> Home {
    let mut h = Home::new();
    h.limits.yield_quiet_interval = Duration::from_millis(120);
    h.limits.health_poll_starting = Duration::from_millis(40);
    h.limits.health_poll_serving = Duration::from_millis(80);
    h.limits.release_measure_poll = Duration::from_millis(40);
    h.limits.release_measure_limit = Duration::from_millis(300);
    h
}

fn sup_with_memory(h: &Home, memory: MemoryProbe) -> Arc<Supervisor> {
    guard::clear(h.dir.path());
    let outside = Outside { memory, ..h.outside() };
    Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside)
}

#[test]
fn pause_stops_one_and_several_slots_and_nothing_answers_while_paused() {
    let h = fast_yield_home();
    for (name, slots) in [("one", 1u64), ("two", 2u64)] {
        h.profile(name, json!({}), json!({"slots": slots}));
    }
    let s = h.supervisor();
    for name in ["one", "two"] {
        let before = serving(&s, name);
        let (pid, port) = (before.pid.unwrap(), before.port.unwrap());
        let op = done(&s, &s.pause(name, false).unwrap());
        assert_eq!((op.kind, op.phase, op.ended_by), (Kind::Pause, Phase::Done, Some(EndedBy::Itself)));
        assert!(!alive(pid));
        assert!(TcpStream::connect(("127.0.0.1", port)).is_err(), "no Runner listens at the old port");

        let i = instance(&s, name);
        assert_eq!((i.state, i.pid, i.port), (State::Stopped, None, None));
        let p = i.pause.expect("instance has pause");
        assert_eq!((p.method, p.port), (PauseMethod::Stop, Some(port)));
        let rel = p.release.expect("release was measured");
        assert_eq!(rel.result, ReleaseResult::ProcessGone);
    }
    s.shutdown(true).unwrap();
}

#[test]
fn pause_drains_without_timeout_waits_for_quiet_readings_and_panes_and_refuses_start_from_step_two() {
    let mut h = fast_yield_home();
    // Even with a tiny default stop drain timeout, a pause never times out a running turn.
    h.limits.drain_timeout_default = Duration::from_millis(200);
    h.limits.yield_quiet_interval = Duration::from_millis(250);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let port = serving(&s, "a").port.unwrap();

    let t1 = turn(port, 700);
    let op = s.pause("a", false).unwrap();

    // Pause is written before waiting or stopping, so a start is refused right away.
    let err = s.start("a", None, None, StartedBy::Cli).unwrap_err();
    assert_eq!(err.code, Code::InstancePaused);
    assert_eq!(s.stop(Kind::Restart, "a", false, None).unwrap_err().code, Code::InstancePaused);
    assert_eq!(s.remove("a").unwrap_err().code, Code::InstancePaused);

    until("draining", S5, || instance(&s, "a").state == State::Draining);
    // A second request sent right after the first finishes resets the three-reading quiet window.
    assert!(t1.join().unwrap().unwrap().contains("stop"));
    std::thread::sleep(Duration::from_millis(60));
    assert!(alive(instance(&s, "a").pid.unwrap()), "still waiting for three quiet readings");
    let t2 = turn(port, 350);

    // A harness running a tool between requests holds the pause in Waiting even after its request ends.
    s.set_busy_panes("a", vec!["pi-1".into(), "deshi-2".into()]).unwrap();
    assert!(t2.join().unwrap().unwrap().contains("stop"));
    until("waiting on panes", S5, || {
        let cur = s.operation(&op.operation_id, false).unwrap();
        cur.phase == Phase::Waiting && cur.waiting_for == ["pi-1", "deshi-2"]
    });
    std::thread::sleep(Duration::from_millis(450));
    assert!(alive(instance(&s, "a").pid.unwrap()), "busy panes hold the drain");

    s.set_busy_panes("a", vec![]).unwrap();
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert_eq!(instance(&s, "a").state, State::Stopped);
    assert!(instance(&s, "a").pause.as_ref().and_then(|p| p.release.as_ref()).is_some());
    s.shutdown(true).unwrap();
}

#[test]
fn cancel_during_drain_restores_serving_and_hurry_or_stopping_behaves_safely() {
    let h = fast_yield_home();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let i0 = serving(&s, "a");
    let (pid, port) = (i0.pid.unwrap(), i0.port.unwrap());

    // Cancel during drain takes the pause back, leaves the turn intact, and removes pause from managed.json.
    let t = turn(port, 1800);
    let op = s.pause("a", false).unwrap();
    until("draining", S5, || s.operation(&op.operation_id, false).unwrap().phase == Phase::Draining);
    let cancelled = s.cancel(&op.operation_id).unwrap();
    assert!(!cancelled.phase.over());
    assert_eq!(done(&s, &op).phase, Phase::Cancelled);
    let after = instance(&s, "a");
    assert_eq!((after.state, after.pid, after.pause), (State::Serving, Some(pid), None));
    let on_disk: Value = serde_json::from_str(&std::fs::read_to_string(h.paths.managed()).unwrap()).unwrap();
    assert_eq!(on_disk["instances"][0]["pause"], Value::Null);
    // An idempotent start works again because the pause was taken back.
    assert_eq!(done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap()).phase, Phase::Done);
    assert!(t.join().unwrap().unwrap().contains("stop"));

    // Hurrying with --now reuses the same pause operation and stops immediately.
    let t_long = turn(port, 20_000);
    let op2 = s.pause("a", false).unwrap();
    until("draining again", S5, || instance(&s, "a").state == State::Draining);
    let hurried = s.pause("a", true).unwrap();
    assert_eq!(hurried.operation_id, op2.operation_id);
    assert_eq!(done(&s, &op2).phase, Phase::Done);
    assert!(t_long.join().unwrap().is_err());
    assert!(instance(&s, "a").pause.is_some());

    // Resume, then verify cancel is refused once SIGTERM has been sent (Phase::Stopping).
    h.profile("a", json!({"ignore_term": true}), json!({}));
    assert_eq!(done(&s, &s.resume("a", StartedBy::Cli).unwrap()).phase, Phase::Done);
    let pid2 = instance(&s, "a").pid.unwrap();
    let op3 = s.pause("a", true).unwrap();
    until("stopping", S5, || instance(&s, "a").state == State::Stopping);
    assert_eq!(s.cancel(&op3.operation_id).unwrap_err().code, Code::Busy);
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid2 as i32), nix::sys::signal::SIGKILL).unwrap();
    assert_eq!(done(&s, &op3).phase, Phase::Done);
    s.shutdown(true).unwrap();
}

#[test]
fn pause_survives_supervisor_restart_app_quit_and_refuses_accidental_start_and_endpoints() {
    let h = fast_yield_home();
    h.profile("cli_one", json!({}), json!({}));
    h.profile("app_one", json!({}), json!({}));
    let theirs = Theirs::start(*h.limits.ports_managed.end(), &h.dir.path().join("cli_one.gguf"));
    until("theirs listens", S5, || TcpStream::connect(("127.0.0.1", *h.limits.ports_managed.end())).is_ok());

    let s = h.supervisor();
    let ep = s.endpoint_add(&format!("http://127.0.0.1:{}", h.limits.ports_managed.end()), Some("ext")).unwrap();
    for who in ["ext", ep.endpoint_id.as_str()] {
        assert_eq!(s.pause(who, false).unwrap_err().code, Code::NotManaged);
        assert_eq!(s.resume(who, StartedBy::Cli).unwrap_err().code, Code::NotManaged);
    }

    s.client_came();
    s.desktop_came();
    done(&s, &s.start("cli_one", Some("cli_one"), None, StartedBy::Cli).unwrap());
    done(&s, &s.start("app_one", Some("app_one"), None, StartedBy::Desktop).unwrap());
    let cli_port = instance(&s, "cli_one").port.unwrap();
    let app_port = instance(&s, "app_one").port.unwrap();

    // Pause cli_one normally; start a drain on app_one and quit the app mid-drain.
    done(&s, &s.pause("cli_one", false).unwrap());
    let app_turn = turn(app_port, 20_000);
    let app_pause = s.pause("app_one", false).unwrap();
    until("app_one drains", S5, || instance(&s, "app_one").state == State::Draining);
    for op in s.desktop_quit() {
        done(&s, &op);
    }
    s.client_left(false);
    assert_eq!(done(&s, &app_pause).phase, Phase::Done);
    assert!(app_turn.join().unwrap().is_err());
    assert!(instance(&s, "app_one").pause.is_some());

    // Restart supervisor: both stay paused, and start/restart/remove remain refused.
    s.shutdown(true).unwrap();
    s.end();

    let s2 = h.supervisor();
    for (name, port) in [("cli_one", cli_port), ("app_one", app_port)] {
        let i = instance(&s2, name);
        assert_eq!((i.state, i.pause.as_ref().and_then(|p| p.port)), (State::Stopped, Some(port)));
        assert_eq!(s2.start(name, None, None, StartedBy::Cli).unwrap_err().code, Code::InstancePaused);
        assert_eq!(s2.stop(Kind::Restart, name, false, None).unwrap_err().code, Code::InstancePaused);
        assert_eq!(s2.remove(name).unwrap_err().code, Code::InstancePaused);
    }
    drop(theirs);
    s2.shutdown(true).unwrap();
}

#[test]
fn release_measurement_covers_confirmed_not_confirmed_unreadable_unified_and_nothing_running() {
    const GIB: u64 = 1024 * 1024 * 1024;
    let h = fast_yield_home();
    h.profile("a", json!({"rss_bytes": 6 * GIB}), json!({}));

    // 1. Confirmed discrete GPU release from recorded nvidia-smi CSV output (5.1 GiB released of 5.2 GiB held >= 80%).
    {
        let calls = Arc::new(AtomicUsize::new(0));
        let c = calls.clone();
        let probe = MemoryProbe::from_fn(move |pid| {
            let step = c.fetch_add(1, SeqCst);
            if step == 0 {
                let p = pid.unwrap_or(0);
                let mut r = MemoryReading::from_nvidia_smi("8192\n", Some(&format!("{p}, /opt/runner, 5325\n")), pid);
                r.ram_available_bytes = Some(32 * GIB);
                r
            } else {
                // First post-stop sample still settling at 4096 MiB, then steady at 2970 MiB (5222 MiB = 5.1 GiB released).
                let gpu = if step == 1 { "4096\n" } else { "2970\n" };
                let mut r = MemoryReading::from_nvidia_smi(gpu, Some(""), None);
                r.ram_available_bytes = Some(33 * GIB);
                r
            }
        });
        let s = sup_with_memory(&h, probe);
        serving(&s, "a");
        done(&s, &s.pause("a", true).unwrap());
        let rel = instance(&s, "a").pause.unwrap().release.unwrap();
        assert_eq!(rel.result, ReleaseResult::Confirmed);
        assert_eq!(rel.process_rss_bytes, Some(6 * GIB));
        assert!(rel.message.contains("5.1 GiB of GPU memory released"), "{}", rel.message);
        s.shutdown(true).unwrap();
        s.end();
    }

    // 2. Not confirmed: another process holds VRAM so card usage falls by < 80%.
    {
        let calls = Arc::new(AtomicUsize::new(0));
        let c = calls.clone();
        let probe = MemoryProbe::from_fn(move |pid| {
            if c.fetch_add(1, SeqCst) == 0 {
                let p = pid.unwrap_or(0);
                MemoryReading::from_nvidia_smi("8192\n", Some(&format!("{p}, /opt/runner, 5120\n777, /usr/bin/python3, 3072\n")), pid)
            } else {
                MemoryReading::from_nvidia_smi("6144\n", Some("777, /usr/bin/python3, 6144\n"), None)
            }
        });
        let s = sup_with_memory(&h, probe);
        done(&s, &s.resume("a", StartedBy::Cli).unwrap());
        done(&s, &s.pause("a", true).unwrap());
        let rel = instance(&s, "a").pause.unwrap().release.unwrap();
        assert_eq!(rel.result, ReleaseResult::NotConfirmed);
        assert!(rel.message.contains("Runner has stopped, but the card still shows 6.0 GiB in use"), "{}", rel.message);
        assert!(rel.message.contains("python3"), "{}", rel.message);
        s.shutdown(true).unwrap();
        s.end();
    }

    // 3. Unreadable card ("Not Supported" / "[N/A]") -> process_gone, not a failure.
    {
        let probe = MemoryProbe::from_fn(|pid| MemoryReading::from_nvidia_smi("[N/A]\n", None, pid));
        let s = sup_with_memory(&h, probe);
        done(&s, &s.resume("a", StartedBy::Cli).unwrap());
        done(&s, &s.pause("a", true).unwrap());
        let rel = instance(&s, "a").pause.unwrap().release.unwrap();
        assert_eq!(rel.result, ReleaseResult::ProcessGone);
        assert_eq!(rel.message, "Runner has stopped. The GPU memory could not be measured");
        s.shutdown(true).unwrap();
        s.end();
    }

    // 4. Unified memory (Apple Silicon stand-in: footprint in /health and available RAM delta >= 80%).
    h.profile("u", json!({"phys_footprint_bytes": 4 * GIB}), json!({}));
    {
        let calls = Arc::new(AtomicUsize::new(0));
        let c = calls.clone();
        let probe = MemoryProbe::from_fn(move |_| MemoryReading {
            ram_available_bytes: Some(if c.fetch_add(1, SeqCst) == 0 { 10 * GIB } else { 14 * GIB }),
            ..MemoryReading::default()
        });
        let s = sup_with_memory(&h, probe);
        serving(&s, "u");
        done(&s, &s.pause("u", true).unwrap());
        let rel = instance(&s, "u").pause.unwrap().release.unwrap();
        assert_eq!(rel.result, ReleaseResult::Confirmed);
        assert_eq!(rel.process_footprint_bytes, Some(4 * GIB));
        assert!(rel.message.contains("unified memory"));
        assert_eq!(rel.released_bytes, Some(4 * GIB));
        s.shutdown(true).unwrap();
        s.end();
    }

    // 5. Nothing is running -> paused with "Nothing to release", and unloaded skips drain.
    {
        let s = h.supervisor();
        done(&s, &s.resume("a", StartedBy::Cli).unwrap());
        let port = instance(&s, "a").port.unwrap();
        get(port, "/unload");
        until("unloaded", S5, || instance(&s, "a").state == State::Unloaded);
        let t0 = Instant::now();
        done(&s, &s.pause("a", false).unwrap());
        assert!(t0.elapsed() < Duration::from_millis(350), "unloaded skips the three-reading drain");
        done(&s, &s.resume("a", StartedBy::Cli).unwrap());
        done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap());
        done(&s, &s.pause("a", false).unwrap());
        let rel = instance(&s, "a").pause.unwrap().release.unwrap();
        assert_eq!((rel.result, rel.message.as_str()), (ReleaseResult::ProcessGone, "Nothing to release"));
        s.shutdown(true).unwrap();
    }
}

#[test]
fn resume_keeps_same_port_falls_back_when_taken_preserves_pause_on_failure_and_keeps_cli_owner() {
    let h = fast_yield_home();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    s.client_came();
    s.desktop_came();

    // Start `lower` on the first port and `a` on the second, then free `lower` so a naive start would pick the first port.
    let lower = serving_as(&s, "lower", "a");
    let a0 = serving(&s, "a");
    let (low_port, a_port) = (lower.port.unwrap(), a0.port.unwrap());
    assert!(a_port > low_port);
    done(&s, &s.stop(Kind::Stop, "lower", true, None).unwrap());

    done(&s, &s.pause("a", false).unwrap());

    // A failed resume keeps the instance paused with its original port preserved.
    h.profile("a", json!({"fail": "error: broken model"}), json!({}));
    let bad = done(&s, &s.resume("a", StartedBy::Desktop).unwrap());
    assert_eq!(bad.phase, Phase::Failed);
    let i_bad = instance(&s, "a");
    assert_eq!((i_bad.state, i_bad.failure.as_ref().map(|f| f.code)), (State::Failed, Some(Code::ExitedAtStart)));
    assert_eq!(i_bad.pause.as_ref().and_then(|p| p.port), Some(a_port), "still paused with the same port");

    // Fix the profile and resume from Desktop: reclaims the exact same port, clears pause, and stays Cli-owned!
    h.profile("a", json!({}), json!({}));
    let ok = done(&s, &s.resume("a", StartedBy::Desktop).unwrap());
    assert_eq!((ok.kind, ok.phase), (Kind::Resume, Phase::Done));
    let a1 = instance(&s, "a");
    assert_eq!((a1.state, a1.port, a1.pause, a1.started_by), (State::Serving, Some(a_port), None, StartedBy::Cli));
    // The resumed server must complete a request. A health poll can miss a whole short turn.
    let response: Value = serde_json::from_str(&get(a_port, "/turn?30")).unwrap();
    assert_eq!(response["finish_reason"], "stop");
    // Because it stayed Cli-owned, desktop_quit does not stop it.
    assert!(s.desktop_quit().is_empty());
    s.client_left(false);
    assert_eq!(instance(&s, "a").state, State::Serving);

    // Pause again, occupy `a_port` with an external process, and verify Resume falls back to another free port.
    done(&s, &s.pause("a", true).unwrap());
    let mut theirs = Theirs::start(a_port, &h.dir.path().join("a.gguf"));
    until("theirs took a_port", S5, || TcpStream::connect(("127.0.0.1", a_port)).is_ok());

    let moved = done(&s, &s.resume("a", StartedBy::Cli).unwrap());
    assert_eq!(moved.phase, Phase::Done, "{:?}", moved.error);
    let a2 = instance(&s, "a");
    assert_eq!((a2.state, a2.pause), (State::Serving, None));
    assert_ne!(a2.port, Some(a_port));
    assert!(theirs.lives());
    drop(theirs);
    s.shutdown(true).unwrap();
}

#[test]
fn crash_during_drain_and_cli_socket_commands_work_end_to_end() {
    let h = fast_yield_home();
    // Use isolated high ports for the CLI subprocess supervisor too so it never collides.
    let s = h.supervisor();
    h.profile("c", json!({}), json!({}));
    let c0 = serving(&s, "c");
    let (pid, port) = (c0.pid.unwrap(), c0.port.unwrap());
    let _t = turn(port, 20_000);
    let op = s.pause("c", false).unwrap();
    until("c drains", S5, || instance(&s, "c").state == State::Draining);
    // Simulate a server crash mid-drain: it stays paused, state becomes Failed, and release is measured.
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), nix::sys::signal::SIGKILL).unwrap();
    assert_eq!(done(&s, &op).phase, Phase::Done);
    let c1 = instance(&s, "c");
    assert_eq!(c1.state, State::Failed);
    assert!(c1.pause.as_ref().and_then(|p| p.release.as_ref()).is_some());
    s.shutdown(true).unwrap();
    s.end();

    // End-to-end CLI + Unix socket check (`dojo-runner pause`, `start` refused, `resume` same port).
    let run_cli = |args: &[&str]| {
        let mut all = args.to_vec();
        all.push("--json");
        let o = guard::output(guard::command(h.dir.path(), DOJO_RUNNER).args(&all));
        let v: Value = serde_json::from_slice(&o.stdout).unwrap_or_else(|e| panic!("{args:?}: {e}: {o:?}"));
        (o.status.code().unwrap(), v)
    };
    let (code, v) = run_cli(&["resume", "c"]);
    assert_eq!((code, &v["ok"]), (0, &json!(true)), "{v}");
    let (_, list) = run_cli(&["list"]);
    let port_cli = list["result"]["instances"][0]["port"].as_u64().unwrap() as u16;

    let (code, v) = run_cli(&["pause", "c", "--now"]);
    assert_eq!((code, &v["result"]["kind"], &v["result"]["phase"]), (0, &json!("pause"), &json!("done")));
    let human = String::from_utf8(guard::output(guard::command(h.dir.path(), DOJO_RUNNER).args(["list"])).stdout).unwrap();
    assert!(human.contains("PAUSED"), "{human}");
    let (_, paused) = run_cli(&["list"]);
    let release = &paused["result"]["instances"][0]["pause"]["release"];
    assert_eq!(release["result"], "process_gone");
    assert!(release["ram_available_before_bytes"].is_null());
    assert!(release["gpu_used_before_bytes"].is_null());

    let (code, refused) = run_cli(&["start", "c"]);
    assert_eq!((code, &refused["error"]["code"]), (1, &json!("instance_paused")));

    // Socket-level `instance.resume` brings `c` back on the exact same port.
    let mut client = Client::find(&h.paths).unwrap().unwrap();
    assert!(client.ask("instance.resume", json!({"instance_id": "c", "force": true})).unwrap().is_err());
    let res_op = client.ask("instance.resume", json!({"instance_id": "c"})).unwrap().unwrap();
    let done_op = client.ask("operation.get", json!({"operation_id": res_op["operation_id"], "wait": true})).unwrap().unwrap();
    assert_eq!(done_op["phase"], json!("done"));
    let (_, list2) = run_cli(&["list"]);
    assert_eq!(list2["result"]["instances"][0]["port"].as_u64(), Some(u64::from(port_cli)));
    assert_eq!(list2["result"]["instances"][0]["pause"], Value::Null);

    assert_eq!(run_cli(&["shutdown", "--stop-instances"]).0, 0);
}

#[test]
fn orphan_pause_and_killed_supervisor_mid_drain_and_cli_usage_checks() {
    let mut h = fast_yield_home();
    h.limits.orphan_wait = Duration::from_millis(100);
    h.profile("orp", json!({"ignore_parent": true}), json!({}));

    // 1. Orphan pause and resume on the same port.
    let first = h.supervisor();
    let orp0 = serving(&first, "orp");
    let (orp_pid, orp_port) = (orp0.pid.unwrap(), orp0.port.unwrap());
    let second = h.supervisor();
    assert_eq!(instance(&second, "orp").failure.unwrap().code, Code::Orphan);
    let pause = done(&second, &second.pause("orp", false).unwrap());
    assert_eq!(pause.phase, Phase::Done, "{:?}", pause.error.as_ref().map(|e| e.code));
    assert!(!alive(orp_pid));
    let paused_orp = instance(&second, "orp");
    assert_eq!((paused_orp.state, paused_orp.pause.as_ref().and_then(|p| p.port)), (State::Stopped, Some(orp_port)));
    let resume = done(&second, &second.resume("orp", StartedBy::Cli).unwrap());
    assert_eq!(resume.phase, Phase::Done, "{:?}", resume.error.as_ref().map(|e| e.code));
    let resumed_orp = instance(&second, "orp");
    assert_eq!((resumed_orp.state, resumed_orp.port, resumed_orp.pause), (State::Serving, Some(orp_port), None));
    assert_ne!(resumed_orp.pid, Some(orp_pid));
    second.shutdown(true).unwrap();
    second.end();
    first.shutdown(true).unwrap();
    first.end();

    // 2. CLI usage checks and killed supervisor mid-drain: pause written in step 2 survives SIGKILL.
    for bad in [&["pause"][..], &["resume"], &["pause", "a", "--force"], &["resume", "a", "--now"]] {
        assert_eq!(guard::output(guard::command(h.dir.path(), DOJO_RUNNER).args(bad)).status.code(), Some(2), "{bad:?}");
    }
    h.profile("k", json!({}), json!({}));
    let run_json = |args: &[&str]| {
        let mut all = args.to_vec();
        all.push("--json");
        let o = guard::output(guard::command(h.dir.path(), DOJO_RUNNER).args(&all));
        let v: Value = serde_json::from_slice(&o.stdout).unwrap();
        (o.status.code().unwrap(), v)
    };
    assert_eq!(run_json(&["start", "k", "--profile", "k"]).0, 0);
    let (_, st0) = run_json(&["status"]);
    let sup_pid = st0["result"]["supervisor"]["pid"].as_u64().unwrap() as u32;
    let k_pid =
        st0["result"]["instances"].as_array().unwrap().iter().find(|i| i["name"] == json!("k")).unwrap()["pid"].as_u64().unwrap() as u32;
    let k_port =
        st0["result"]["instances"].as_array().unwrap().iter().find(|i| i["name"] == json!("k")).unwrap()["port"].as_u64().unwrap() as u16;

    let _t = turn(k_port, 20_000);
    let (code, p_op) = run_json(&["pause", "k", "--no-wait"]);
    assert_eq!((code, &p_op["ok"]), (0, &json!(true)));

    // Kill the supervisor during the drain; its Runner child ends with it, and the pause stays without a measured release.
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(sup_pid as i32), nix::sys::signal::SIGKILL).unwrap();
    until("runner ends with killed supervisor", S5, || !alive(k_pid));

    let (_, st1) = run_json(&["status"]);
    let k_after = st1["result"]["instances"].as_array().unwrap().iter().find(|i| i["name"] == json!("k")).unwrap().clone();
    assert_eq!(k_after["state"], json!("stopped"));
    assert_eq!(k_after["pause"]["port"], json!(k_port));
    assert_eq!(k_after["pause"]["release"], Value::Null);
    assert_eq!(run_json(&["start", "k"]).1["error"]["code"], json!("instance_paused"));

    assert_eq!(run_json(&["resume", "k"]).0, 0);
    let (_, st2) = run_json(&["status"]);
    let k_res = st2["result"]["instances"].as_array().unwrap().iter().find(|i| i["name"] == json!("k")).unwrap().clone();
    assert_eq!((&k_res["state"], &k_res["port"], &k_res["pause"]), (&json!("serving"), &json!(k_port), &Value::Null));
    assert_eq!(run_json(&["shutdown", "--stop-instances"]).0, 0);
}
