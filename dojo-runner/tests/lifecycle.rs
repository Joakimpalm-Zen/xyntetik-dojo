//! Instances against a fake Runner, with the supervisor in this process.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::limits::Limits;
use dojo_runner::supervisor::{Supervisor, Told, Topic};
use serde_json::{Value, json};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::time::{Duration, Instant};

const S5: Duration = Duration::from_secs(5);

#[test]
fn start_status_stop() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 400}), json!({"context": {"mode": "fixed", "tokens": 8192}}));
    let s = h.supervisor();
    let op = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    assert_eq!((op.kind, op.phase), (Kind::Start, Phase::Queued));
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    let i = instance(&s, "a");
    assert!(i.pid.is_some() && i.port.is_some() && i.context.is_none(), "{i:?}");
    assert_eq!(i.operation_id.as_ref(), Some(&op.operation_id));
    assert_eq!(done(&s, &op).phase, Phase::Done);

    let i = instance(&s, "a");
    assert_eq!((i.state, i.context, i.slots, i.active_requests), (State::Serving, Some(8192), Some(1), Some(0)));
    assert_eq!((i.resident_model.as_deref(), i.runner_version.as_deref()), (Some("fake.gguf"), Some("1.25.1")));
    assert_eq!((i.operation_id, i.failure, i.started_by), (None, None, StartedBy::Cli));
    let pid = i.pid.unwrap();

    let op = done(&s, &s.stop(Kind::Stop, "a", false, None).unwrap());
    assert_eq!((op.phase, op.ended_by), (Phase::Done, Some(EndedBy::Itself)));
    assert!(!alive(pid));
    let i = instance(&s, "a");
    assert_eq!((i.state, i.pid, i.port, i.context, i.failure), (State::Stopped, None, None, None, None));
    let op = done(&s, &s.stop(Kind::Stop, &i.instance_id, false, None).unwrap());
    assert_eq!(op.ended_by, Some(EndedBy::AlreadyStopped));
}

#[test]
fn two_starts_are_one_operation_and_one_process() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 300}), json!({}));
    h.profile("b", json!({}), json!({}));
    let s = h.supervisor();
    let one = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    let two = s.start("a", None, None, StartedBy::Desktop).unwrap();
    assert_eq!(one.operation_id, two.operation_id);
    assert_eq!(s.start("a", Some("b"), None, StartedBy::Cli).unwrap_err().code, Code::Busy);
    done(&s, &one);
    let i = instance(&s, "a");
    assert_eq!(i.started_by, StartedBy::Cli, "it keeps who started the process");
    // Once it serves, the same start is done at once and changes nothing. Another profile is refused.
    assert_eq!(done(&s, &s.start("a", Some("a"), None, StartedBy::Desktop).unwrap()).phase, Phase::Done);
    assert_eq!((instance(&s, "a").pid, instance(&s, "a").started_by), (i.pid, StartedBy::Cli));
    assert_eq!(s.start("a", Some("b"), None, StartedBy::Cli).unwrap_err().code, Code::Busy);
    s.shutdown(true).unwrap();
}

#[test]
fn instances_that_load_at_the_same_time_get_different_ports() {
    let h = Home::new();
    let s = h.supervisor();
    let ops: Vec<_> = ["a", "b", "c", "d"]
        .iter()
        .map(|n| {
            h.profile(n, json!({"load_ms": 500}), json!({}));
            s.start(n, Some(n), None, StartedBy::Cli).unwrap()
        })
        .collect();
    for op in &ops {
        let op = done(&s, op);
        assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    }
    let mut ports: Vec<_> = s.instances().unwrap().iter().map(|i| i.port.unwrap()).collect();
    ports.sort();
    ports.dedup();
    assert_eq!(ports.len(), 4);
    s.shutdown(true).unwrap();
}

/// Two homes stand for two users. What keeps their ports apart is the system's, and the same for every user.
#[test]
fn two_supervisors_do_not_give_the_same_port() {
    let (one, mut two) = (Home::new(), Home::new());
    two.limits.ports_managed = one.limits.ports_managed.clone();
    // It loads until it is stopped, so that nothing here depends on how quick this machine is.
    one.profile("a", json!({"load_ms": 600_000}), json!({}));
    two.profile("b", json!({}), json!({}));
    let (a, b) = (one.supervisor(), two.supervisor());
    let loads = || until("loading", Duration::from_secs(20), || instance(&a, "a").state == State::Starting);
    let refused = |port| {
        // Nothing listens there yet. Asked for by number, it is refused at once, and not after a load.
        let e = done(&b, &b.start("same", Some("b"), port, StartedBy::Cli).unwrap()).error.unwrap();
        assert!(e.code == Code::PortInUse && e.message.contains("another user's Dojo"), "{e}");
    };
    a.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    loads();
    let port = instance(&a, "a").port;
    refused(port);
    assert_ne!(serving(&b, "b").port, port);
    done(&a, &a.stop(Kind::Stop, "a", true, None).unwrap());
    // The same while a restart loads.
    one.profile("a", json!({}), json!({}));
    assert_eq!(serving(&a, "a").port, port);
    one.profile("a", json!({"load_ms": 600_000}), json!({}));
    a.stop(Kind::Restart, "a", true, None).unwrap();
    loads();
    refused(None);
    done(&a, &a.stop(Kind::Stop, "a", true, None).unwrap());
    assert_eq!(done(&b, &b.start("same", None, None, StartedBy::Cli).unwrap()).phase, Phase::Done, "a stop gives it back");
    assert_eq!(instance(&b, "same").port, port);
    a.shutdown(true).unwrap();
    b.shutdown(true).unwrap();
}

#[test]
fn only_a_stopped_instance_can_be_removed() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 300}), json!({}));
    h.profile("bad", json!({"fail": "error: no"}), json!({}));
    let s = h.supervisor();
    let op = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    assert_eq!(s.remove("a").unwrap_err().code, Code::Busy, "it starts");
    done(&s, &op);
    assert_eq!(s.remove("a").unwrap_err().code, Code::Busy, "it serves");
    done(&s, &s.start("bad", Some("bad"), None, StartedBy::Cli).unwrap());
    s.remove("bad").unwrap();
    assert_eq!(s.remove("bad").unwrap_err().code, Code::NotFound);
    // The others are still themselves, and the name is free for a new one.
    let first = instance(&s, "a");
    assert_eq!(done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap()).phase, Phase::Done);
    s.remove(&first.instance_id).unwrap();
    assert!(s.instances().unwrap().is_empty());
    assert_ne!(serving(&s, "a").instance_id, first.instance_id);
    s.shutdown(true).unwrap();
}

#[test]
fn several_slots_are_not_taken_for_unloaded_and_an_unloaded_one_is() {
    let h = Home::new();
    h.profile("two", json!({}), json!({"slots": 2}));
    h.profile("one", json!({"reload_ms": 1000}), json!({}));
    let s = h.supervisor();
    let i = serving(&s, "two");
    assert_eq!((i.state, i.resident_model.as_deref(), i.slots), (State::Serving, Some("fake.gguf"), Some(2)));
    let i = serving(&s, "one");
    get(i.port.unwrap(), "/unload");
    until("unloaded", S5, || instance(&s, "one").state == State::Unloaded);
    let i = instance(&s, "one");
    assert_eq!((i.resident_model, i.context), (None, Some(4096)), "the context it will have again, and not 0");
    let t = turn(i.port.unwrap(), 100);
    until("loading", S5, || instance(&s, "one").state == State::Loading);
    t.join().unwrap().unwrap();
    until("loaded again", S5, || instance(&s, "one").state == State::Serving);
    s.shutdown(true).unwrap();
}

#[test]
fn a_stop_waits_for_the_turn_and_can_be_hurried() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let port = serving(&s, "a").port.unwrap();
    let t = turn(port, 1200);
    let began = Instant::now();
    let op = s.stop(Kind::Stop, "a", false, None).unwrap();
    until("draining", S5, || instance(&s, "a").state == State::Draining);
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert!(began.elapsed() >= Duration::from_millis(900));
    assert!(t.join().unwrap().unwrap().contains("stop"), "the turn ended by itself");

    let port = serving(&s, "a").port.unwrap();
    let t = turn(port, 20_000);
    let op = s.stop(Kind::Stop, "a", false, None).unwrap();
    until("draining", S5, || instance(&s, "a").state == State::Draining);
    assert_eq!(s.stop(Kind::Stop, "a", true, None).unwrap().operation_id, op.operation_id, "the same stop, hurried");
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert!(t.join().unwrap().is_err());
}

#[test]
fn at_the_drain_timeout_it_goes_on_serving() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let i = serving(&s, "a");
    let t = turn(i.port.unwrap(), 2500);
    for kind in [Kind::Stop, Kind::Restart] {
        let op = done(&s, &s.stop(kind, "a", false, Some(Duration::from_millis(400))).unwrap());
        assert_eq!((op.phase, op.error.unwrap().code), (Phase::Failed, Code::DrainTimeout));
        assert_eq!((instance(&s, "a").state, instance(&s, "a").pid), (State::Serving, i.pid));
    }
    assert!(t.join().unwrap().is_ok());
    s.shutdown(true).unwrap();
}

#[test]
fn a_restart_keeps_the_port_and_who_started_it() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    s.desktop_came();
    // With a lower port free by then, so that the same one again is no accident.
    let lower = serving_as(&s, "lower", "a");
    done(&s, &s.start("a", Some("a"), None, StartedBy::Desktop).unwrap());
    let a = instance(&s, "a");
    assert!(a.port > lower.port);
    done(&s, &s.stop(Kind::Stop, "lower", true, None).unwrap());
    let op = done(&s, &s.stop(Kind::Restart, "a", false, None).unwrap());
    assert_eq!((op.phase, op.ended_by), (Phase::Done, Some(EndedBy::Itself)));
    let b = instance(&s, "a");
    assert_eq!((b.port, b.started_by, b.instance_id, b.state), (a.port, StartedBy::Desktop, a.instance_id, State::Serving));
    assert_ne!(a.pid, b.pid);
    s.shutdown(true).unwrap();
}

#[test]
fn a_stop_overtakes_a_start_and_a_restart() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 60_000}), json!({}));
    let s = h.supervisor();
    let start = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    let pid = instance(&s, "a").pid.unwrap();
    assert_eq!(s.stop(Kind::Restart, "a", false, None).unwrap_err().code, Code::Busy);
    let t = Instant::now();
    assert_eq!(done(&s, &s.stop(Kind::Stop, "a", false, None).unwrap()).phase, Phase::Done);
    assert!(t.elapsed() < S5);
    assert_eq!(done(&s, &start).phase, Phase::Cancelled);
    assert!(!alive(pid));
    assert_eq!((instance(&s, "a").state, instance(&s, "a").failure), (State::Stopped, None));
}

#[test]
fn an_operation_can_be_taken_back() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 600_000}), json!({}));
    let s = h.supervisor();
    let start = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    let pid = instance(&s, "a").pid.unwrap();
    s.cancel(&start.operation_id).unwrap();
    assert_eq!(done(&s, &start).phase, Phase::Cancelled);
    let i = instance(&s, "a");
    assert_eq!((i.state, i.failure, i.operation_id, alive(pid)), (State::Stopped, None, None, false));

    // A stop that waits for a turn goes back, and so does a restart. The turn is not touched.
    h.profile("a", json!({}), json!({}));
    let i = serving(&s, "a");
    let t = turn(i.port.unwrap(), 2500);
    for kind in [Kind::Stop, Kind::Restart] {
        let op = s.stop(kind, "a", false, None).unwrap();
        until("draining", S5, || instance(&s, "a").state == State::Draining);
        s.cancel(&op.operation_id).unwrap();
        assert_eq!(done(&s, &op).phase, Phase::Cancelled);
        assert_eq!((instance(&s, "a").state, instance(&s, "a").pid), (State::Serving, i.pid));
    }
    assert!(t.join().unwrap().is_ok());

    // A restart that has stopped the old one already ends with nothing running, and says so.
    h.profile("a", json!({"load_ms": 600_000}), json!({}));
    let op = s.stop(Kind::Restart, "a", true, None).unwrap();
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    s.cancel(&op.operation_id).unwrap();
    assert_eq!((done(&s, &op).phase, instance(&s, "a").state), (Phase::Cancelled, State::Stopped));

    // SIGTERM cannot be taken back.
    h.profile("a", json!({"ignore_term": true}), json!({}));
    let pid = serving(&s, "a").pid.unwrap();
    let op = s.stop(Kind::Stop, "a", true, None).unwrap();
    until("stopping", S5, || instance(&s, "a").state == State::Stopping);
    assert_eq!(s.cancel(&op.operation_id).unwrap_err().code, Code::Busy);
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), nix::sys::signal::SIGKILL).unwrap();
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert_eq!(s.cancel(&op.operation_id).unwrap().phase, Phase::Done, "over is over");
    assert_eq!(s.cancel("op-x").unwrap_err().code, Code::NotFound);
}

/// A client that reads slowly gets the newest state, and nothing waits for it.
#[test]
fn a_watch_tells_what_changed_and_holds_nobody_up() {
    let mut h = Home::new();
    h.limits.endpoint_poll = Duration::from_millis(200);
    h.profile("a", json!({}), json!({}));
    let theirs = Theirs::start(*h.limits.ports_managed.end(), &h.dir.path().join("a.gguf"));
    let s = h.supervisor();
    s.endpoint_add(&format!("http://127.0.0.1:{}", h.limits.ports_managed.end()), Some("hand")).unwrap();
    until("theirs is seen", S5, || s.status().unwrap()["endpoints"][0]["reachable"] == json!(true));
    let (tx, rx) = std::sync::mpsc::sync_channel(0);
    let watching = s.clone();
    let w = std::thread::spawn(move || {
        let tell = |t| {
            let t = match t {
                Told::First(v) => ("first".to_string(), v),
                Told::Changed(topic, v) => (json!(topic).as_str().unwrap().to_string(), v),
                Told::Removed(topic, id) => ("removed".to_string(), json!([topic, id])),
            };
            tx.send(t).is_ok()
        };
        watching.watch(&[Topic::Instance, Topic::Endpoint], &|| true, &mut { tell }).unwrap();
    });
    let next = || rx.recv_timeout(S5).unwrap();
    let (kind, first) = next();
    assert_eq!((kind.as_str(), &first["instances"], first["supervisor"]["protocol"].as_u64()), ("first", &json!([]), Some(1)));
    // Nobody reads for a whole life of an instance.
    let id = serving(&s, "a").instance_id;
    done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap());
    let mut last = next();
    let mut told = 1;
    while last.1["state"] != json!("stopped") || last.1["operation_id"] != json!(null) {
        assert_eq!((last.0.as_str(), last.1["instance_id"].as_str()), ("instance", Some(id.as_str())), "no other topic");
        last = next();
        told += 1;
    }
    assert!(told <= 4, "only what holds now is told, not each step: {told}");
    assert!(
        rx.recv_timeout(Duration::from_millis(1500)).is_err(),
        "no change, no word, though the attached server was looked at again and again"
    );
    s.remove("a").unwrap();
    assert_eq!(next(), ("removed".to_string(), json!(["instance", id])));
    drop(theirs);
    let (kind, e) = next();
    assert_eq!((kind.as_str(), &e["name"], &e["reachable"]), ("endpoint", &json!("hand"), &json!(false)));
    assert!(e["checked_at"].is_string());
    drop(rx);
    serving(&s, "a");
    w.join().unwrap();
    s.shutdown(true).unwrap();
}

#[test]
fn one_that_ignores_sigterm_is_killed_and_the_operation_says_so() {
    let mut h = Home::new();
    h.limits.stop_kill_after = Duration::from_millis(600);
    h.profile("a", json!({"ignore_term": true}), json!({}));
    let s = h.supervisor();
    let pid = serving(&s, "a").pid.unwrap();
    let op = done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap());
    assert_eq!((op.phase, op.ended_by), (Phase::Done, Some(EndedBy::Sigkill)));
    assert!(!alive(pid));
    assert_eq!(instance(&s, "a").state, State::Stopped);
}

#[test]
fn a_failed_start_gives_runners_own_line() {
    let h = Home::new();
    h.profile("a", json!({"fail": "error: x.gguf is not a GGUF file"}), json!({}));
    let s = h.supervisor();
    let op = done(&s, &s.start("a", Some("a"), None, StartedBy::Cli).unwrap());
    let e = op.error.unwrap();
    assert_eq!((op.phase, e.code, e.message.as_str()), (Phase::Failed, Code::ExitedAtStart, "error: x.gguf is not a GGUF file"));
    let f = instance(&s, "a").failure.unwrap();
    assert_eq!((f.exit_code, f.signal), (Some(1), None));
    assert!(f.log_tail.iter().any(|l| l.starts_with("loading ")), "{:?}", f.log_tail);
}

#[test]
fn one_that_dies_while_serving_is_failed_and_not_restarted() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let i = serving(&s, "a");
    let (pid, port) = (i.pid.unwrap(), i.port.unwrap());
    nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), nix::sys::signal::SIGKILL).unwrap();
    until("failed", S5, || instance(&s, "a").state == State::Failed);
    assert!(std::net::UdpSocket::bind(("127.0.0.1", port)).is_ok(), "its port is given back");
    let f = instance(&s, "a").failure.unwrap();
    assert_eq!((f.code, f.signal), (Code::Killed, Some(9)));
    std::thread::sleep(Duration::from_millis(500));
    assert_eq!(instance(&s, "a").state, State::Failed);
    serving(&s, "a");
    s.shutdown(true).unwrap();
}

#[test]
fn one_that_stops_answering_gets_a_warning_and_is_left_alone() {
    let mut h = Home::new();
    h.limits.health_timeout = Duration::from_millis(200);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let i = serving(&s, "a");
    get(i.port.unwrap(), "/hang");
    until("the warning", S5, || instance(&s, "a").warnings == ["not_answering"]);
    let now = instance(&s, "a");
    assert_eq!((now.state, now.pid, now.active_requests), (State::Serving, i.pid, None));
    assert_eq!(done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap()).phase, Phase::Done);
}

#[test]
fn a_taken_port_is_refused_before_the_load_and_the_server_there_is_left_alone() {
    let h = Home::new();
    h.profile("theirs", json!({}), json!({}));
    h.profile("ours", json!({"load_ms": 30_000}), json!({}));
    // A server somebody started by hand, at the first port of the range.
    let port = *h.limits.ports_managed.start();
    let mut theirs = Theirs::start(port, &h.dir.path().join("theirs.gguf"));
    until("theirs serves", S5, || std::net::TcpStream::connect(("127.0.0.1", port)).is_ok());

    let s = h.supervisor();
    let t = Instant::now();
    let op = done(&s, &s.start("ours", Some("ours"), Some(port), StartedBy::Cli).unwrap());
    let e = op.error.unwrap();
    assert_eq!((e.code, e.retryable), (Code::PortInUse, true));
    assert!(e.message.contains(&format!("pid {}", theirs.pid())), "{}", e.message);
    assert!(t.elapsed() < S5, "refused before the load");

    // Attached, it is described, and no operation touches it.
    let e = s.endpoint_add(&format!("http://127.0.0.1:{port}"), Some("hand")).unwrap();
    assert_eq!((e.origin.as_str(), e.reachable, e.server.as_deref()), ("attached", true, Some("runner")));
    assert_eq!((e.resident_model.as_deref(), e.context, e.runner_version.as_deref()), (Some("fake.gguf"), Some(4096), Some("1.25.1")));
    for who in ["hand", e.endpoint_id.as_str()] {
        assert_eq!(s.stop(Kind::Stop, who, true, None).unwrap_err().code, Code::NotManaged);
        assert_eq!(s.stop(Kind::Restart, who, true, None).unwrap_err().code, Code::NotManaged);
    }
    // Without a fixed port, the next free one is taken.
    h.profile("ours", json!({}), json!({}));
    let mine = s.start("mine", Some("ours"), None, StartedBy::Cli).unwrap();
    done(&s, &mine);
    assert_eq!(instance(&s, "mine").port, Some(port + 1));
    let url = instance(&s, "mine").url_here.unwrap();
    assert_eq!(s.endpoint_add(&url, None).unwrap_err().code, Code::InvalidRequest, "a managed one is not attached as well");
    s.shutdown(true).unwrap();
    assert!(theirs.lives(), "it survives a stop, a restart and a shutdown");
}

#[test]
fn a_port_taken_during_the_load_is_found_and_not_adopted() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 30_000}), json!({}));
    h.profile("theirs", json!({}), json!({}));
    let s = h.supervisor();
    let op = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    let i = instance(&s, "a");
    let mut theirs = Theirs::start(i.port.unwrap(), &h.dir.path().join("theirs.gguf"));
    let t = Instant::now();
    let e = done(&s, &op).error.unwrap();
    assert_eq!(e.code, Code::PortInUse);
    assert!(e.message.contains(&format!("pid {}", theirs.pid())), "{}", e.message);
    assert!(t.elapsed() < S5, "our own was ended in the middle of its load");
    assert!(!alive(i.pid.unwrap()) && theirs.lives());
    drop(theirs);

    // The same with something that is no Runner and answers nothing: Runner's own end tells it then.
    h.profile("b", json!({"load_ms": 600}), json!({}));
    let op = s.start("b", Some("b"), None, StartedBy::Cli).unwrap();
    until("loading", S5, || instance(&s, "b").state == State::Starting);
    let _held = TcpListener::bind(("127.0.0.1", instance(&s, "b").port.unwrap())).unwrap();
    let e = done(&s, &op).error.unwrap();
    assert!(e.code == Code::PortInUse && e.message.starts_with("error: cannot bind"), "{e}");
}

#[test]
fn desktop_instances_end_with_the_app_and_the_others_stay() {
    let mut h = Home::new();
    h.limits.desktop_grace = Duration::from_millis(700);
    for n in ["d", "c"] {
        h.profile(n, json!({}), json!({}));
    }
    let s = h.supervisor();
    let start = |n: &str, by| assert_eq!(done(&s, &s.start(n, Some(n), None, by).unwrap()).phase, Phase::Done);
    s.client_came();
    s.desktop_came();
    start("d", StartedBy::Desktop);
    start("c", StartedBy::Cli);

    // The connection is lost and comes back within the grace.
    s.client_left(true);
    std::thread::sleep(Duration::from_millis(300));
    s.client_came();
    s.desktop_came();
    std::thread::sleep(Duration::from_millis(900));
    assert_eq!(instance(&s, "d").state, State::Serving);
    // Lost for good: the app crashed.
    s.client_left(true);
    until("d stops", S5, || instance(&s, "d").state == State::Stopped);
    assert_eq!(instance(&s, "c").state, State::Serving);

    // A quit stops them at once, one that still loads among them.
    h.profile("d", json!({"load_ms": 30_000}), json!({}));
    s.client_came();
    s.desktop_came();
    let op = s.start("d", None, None, StartedBy::Desktop).unwrap();
    until("loading", S5, || instance(&s, "d").state == State::Starting);
    for op in s.desktop_quit() {
        assert_eq!(done(&s, &op).phase, Phase::Done);
    }
    assert_eq!(done(&s, &op).phase, Phase::Cancelled);
    assert_eq!((instance(&s, "d").state, instance(&s, "c").state), (State::Stopped, State::Serving));
    s.shutdown(true).unwrap();
}

/// Two windows of the app, each a process of its own. Nothing says which of them started an instance, so the last one
/// to leave ends all of the app's, and it makes no difference whether the other one quit or crashed.
#[test]
fn the_apps_instances_stay_until_its_last_window_is_gone() {
    let mut h = Home::new();
    h.limits.desktop_grace = Duration::from_millis(300);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let window = || {
        s.client_came();
        s.desktop_came();
    };
    for crashes in [false, true] {
        window();
        window();
        assert_eq!(done(&s, &s.start("a", Some("a"), None, StartedBy::Desktop).unwrap()).phase, Phase::Done);
        if crashes {
            s.client_left(true);
        } else {
            assert!(s.desktop_quit().is_empty());
            s.client_left(false);
        }
        std::thread::sleep(Duration::from_millis(700));
        assert_eq!(instance(&s, "a").state, State::Serving, "{crashes}");
        assert_eq!(s.desktop_quit().len(), 1);
        s.client_left(false);
        until("it ends with the last one", S5, || instance(&s, "a").state == State::Stopped);
    }
    s.shutdown(true).unwrap();
}

/// The app's are those that the app started, also when the supervisor is another by then, and a stopped one
/// belongs to whoever starts it again.
#[test]
fn a_stopped_instance_belongs_to_whoever_brings_it_back() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    s.desktop_came();
    for (name, by) in [("app", StartedBy::Desktop), ("hand", StartedBy::Cli), ("live", StartedBy::Cli)] {
        assert_eq!(done(&s, &s.start(name, Some("a"), None, by).unwrap()).phase, Phase::Done);
    }
    for name in ["app", "hand"] {
        done(&s, &s.stop(Kind::Stop, name, true, None).unwrap());
    }
    let restart = |s: &Arc<Supervisor>, name: &str, by| {
        assert_eq!(done(s, &s.stop_for(Kind::Restart, name, true, None, by).unwrap()).phase, Phase::Done);
        instance(s, name).started_by
    };
    // Each is brought back by the other of the two. The third runs, and a restart changes nothing about it.
    assert_eq!(restart(&s, "app", StartedBy::Cli), StartedBy::Cli);
    assert_eq!(restart(&s, "hand", StartedBy::Desktop), StartedBy::Desktop);
    assert_eq!(restart(&s, "live", StartedBy::Desktop), StartedBy::Cli);
    s.desktop_quit().iter().for_each(|o| drop(done(&s, o)));
    let state = |s: &Supervisor, name: &str| instance(s, name).state;
    assert_eq!([state(&s, "app"), state(&s, "hand"), state(&s, "live")], [State::Serving, State::Stopped, State::Serving]);
    s.shutdown(true).unwrap();
    s.end();

    let s = h.supervisor();
    s.desktop_came();
    assert_eq!(restart(&s, "hand", StartedBy::Desktop), StartedBy::Desktop);
    s.desktop_quit().iter().for_each(|o| drop(done(&s, o)));
    assert_eq!(state(&s, "hand"), State::Stopped);
    s.shutdown(true).unwrap();
}

struct Ends(u32, String);

impl Ends {
    fn with_the_test(pid: u32) -> Self {
        Self(pid, dojo_runner::process::start_time(pid).unwrap())
    }
}

impl Drop for Ends {
    fn drop(&mut self) {
        if alive(self.0) && dojo_runner::process::start_time(self.0).as_deref() == Some(&self.1) {
            let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(self.0 as i32), nix::sys::signal::Signal::SIGKILL);
        }
    }
}

/// Its supervisor was killed and it did not end. It is still the app's, and the app does not come back.
#[test]
fn an_orphan_of_the_app_ends_when_the_app_stays_away() {
    let mut h = Home::new();
    (h.limits.orphan_wait, h.limits.desktop_grace) = (Duration::from_millis(100), Duration::from_millis(700));
    h.profile("a", json!({"ignore_parent": true}), json!({}));
    let first = h.supervisor();
    first.desktop_came();
    done(&first, &first.start("app", Some("a"), None, StartedBy::Desktop).unwrap());
    done(&first, &first.start("hand", Some("a"), None, StartedBy::Cli).unwrap());
    let pid = |name: &str| instance(&first, name).pid.unwrap();
    let (app, hand) = (pid("app"), pid("hand"));
    // They watch no parent. However this test ends, they do too.
    let _ends = [Ends::with_the_test(app), Ends::with_the_test(hand)];
    // The second one believes that the first is gone.
    let second = h.supervisor();
    assert_eq!(instance(&second, "app").failure.unwrap().code, Code::Orphan);
    until("the app's ends", S5, || !alive(app));
    assert!(alive(hand));
    second.shutdown(true).unwrap();
    assert!(!alive(hand));
    first.shutdown(true).unwrap();
}

/// The app was away for a moment only. Nothing is stopped, and what it started still ends with it.
#[test]
fn an_orphan_of_the_app_stays_when_the_app_comes_back() {
    let mut h = Home::new();
    (h.limits.orphan_wait, h.limits.desktop_grace) = (Duration::from_millis(100), Duration::from_millis(700));
    h.profile("a", json!({"ignore_parent": true}), json!({}));
    let first = h.supervisor();
    first.desktop_came();
    done(&first, &first.start("app", Some("a"), None, StartedBy::Desktop).unwrap());
    let i = instance(&first, "app");
    let app = i.pid.unwrap();
    let _ends = Ends::with_the_test(app);
    let second = h.supervisor();
    second.desktop_came();
    std::thread::sleep(Duration::from_millis(1500));
    assert!(alive(app) && TcpStream::connect(("127.0.0.1", i.port.unwrap())).is_ok(), "it serves on");
    assert_eq!((instance(&second, "app").pid, instance(&second, "app").port), (i.pid, i.port));
    let ops = second.desktop_quit();
    assert_eq!(ops.len(), 1);
    done(&second, &ops[0]);
    assert!(!alive(app));
    second.shutdown(true).unwrap();
    first.shutdown(true).unwrap();
}

/// The app is gone, and its server has a turn that somebody may be waiting for. Nobody has decided to end it.
#[test]
fn a_turn_that_runs_outlasts_an_app_that_is_lost() {
    let mut h = Home::new();
    (h.limits.desktop_grace, h.limits.drain_timeout_default) = (Duration::from_millis(300), Duration::from_secs(4));
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let state = || instance(&s, "app").state;
    let round = |ms| {
        s.client_came();
        s.desktop_came();
        done(&s, &s.start("app", Some("a"), None, StartedBy::Desktop).unwrap());
        let t = turn(instance(&s, "app").port.unwrap(), ms);
        s.client_left(true);
        until("it is waited for", S5, || state() == State::Draining);
        t
    };
    // The turn ends, and then the server.
    let t = round(2500);
    assert!(t.join().unwrap().unwrap().contains("stop"));
    until("it stops", S5, || state() == State::Stopped);

    // The app is back before that, and has its server as it was.
    let t = round(2500);
    let op = instance(&s, "app").operation_id.unwrap();
    s.client_came();
    s.desktop_came();
    assert_eq!(s.operation(&op, true).unwrap().phase, Phase::Cancelled);
    assert!(t.join().unwrap().is_ok());
    std::thread::sleep(Duration::from_millis(600));
    assert_eq!(state(), State::Serving);
    // It quits. That was decided by a person, and waits for nothing.
    let t = turn(instance(&s, "app").port.unwrap(), 20_000);
    let began = Instant::now();
    s.desktop_quit().iter().for_each(|o| drop(done(&s, o)));
    assert!(began.elapsed() < S5 && state() == State::Stopped && t.join().unwrap().is_err());

    // A turn without an end: at the limit nobody is left who would stop it later.
    let t = round(20_000);
    until("it stops at the limit", Duration::from_secs(8), || state() == State::Stopped);
    assert!(t.join().unwrap().is_err());
    s.shutdown(true).unwrap();
}

/// A lost app and a person want the same stop, in either order. Each has its own wait in it.
#[test]
fn a_stop_that_a_person_asked_for_is_not_taken_back_by_an_app() {
    let mut h = Home::new();
    (h.limits.desktop_grace, h.limits.drain_timeout_default) = (Duration::from_millis(200), Duration::from_secs(2));
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let state = || instance(&s, "app").state;
    let up = || {
        s.client_came();
        s.desktop_came();
        done(&s, &s.start("app", Some("a"), None, StartedBy::Desktop).unwrap());
        turn(instance(&s, "app").port.unwrap(), 20_000)
    };
    let is_lost = || s.client_left(true);
    let is_back = || {
        s.client_came();
        s.desktop_came();
    };
    let person = |limit: u64| s.stop(Kind::Stop, "app", false, Some(Duration::from_millis(limit))).unwrap().operation_id;
    let waits = || until("it is waited for", S5, || state() == State::Draining);
    let over = |op: &str| s.operation(op, true).unwrap();

    // The app is lost, a person asks for the same stop, and the app is back. The person's wait counts now.
    let t = up();
    is_lost();
    waits();
    let automatic = instance(&s, "app").operation_id.unwrap();
    let op = person(1000);
    assert_eq!(op, automatic, "it is the same stop");
    is_back();
    let e = over(&op).error.unwrap();
    assert_eq!((e.code, state()), (Code::DrainTimeout, State::Serving), "{e}");
    // The same, and the person does not wait.
    is_lost();
    waits();
    let op = s.stop(Kind::Stop, "app", true, None).unwrap().operation_id;
    is_back();
    assert_eq!((over(&op).phase, state()), (Phase::Done, State::Stopped));
    assert!(t.join().unwrap().is_err());

    // The other order. The app's loss has its own wait from then on, and neither is cut short by the other.
    is_lost();
    let t = up();
    let op = person(600);
    waits();
    is_lost();
    let began = Instant::now();
    let o = over(&op);
    assert_eq!((o.phase, state()), (Phase::Done, State::Stopped), "{o:?}");
    assert!(began.elapsed() > Duration::from_millis(2000) && began.elapsed() < Duration::from_secs(4), "{:?}", began.elapsed());
    assert!(t.join().unwrap().is_err());
    let t = up();
    let op = person(3500);
    waits();
    let began = Instant::now();
    is_lost();
    assert_eq!((over(&op).phase, state()), (Phase::Done, State::Stopped));
    assert!(began.elapsed() > Duration::from_millis(3300), "the person said that it may take that long: {:?}", began.elapsed());
    assert!(t.join().unwrap().is_err());
    // And with the app back in between, the person's stop goes on as if nothing had been.
    let t = up();
    let op = person(1500);
    waits();
    is_lost();
    std::thread::sleep(Duration::from_millis(600));
    is_back();
    assert_eq!(over(&op).error.unwrap().code, Code::DrainTimeout);
    assert_eq!(state(), State::Serving);

    // A person takes back the stop of a lost app's server. It is theirs then: no app's end stops it, and it shows.
    is_lost();
    waits();
    let op = instance(&s, "app").operation_id.unwrap();
    s.cancel(&op).unwrap();
    assert_eq!((over(&op).phase, state()), (Phase::Cancelled, State::Serving));
    let i = instance(&s, "app");
    let change = i.owner_change.unwrap();
    assert_eq!((i.started_by, change.from), (StartedBy::Cli, StartedBy::Desktop));
    assert!(change.reason.contains("somebody cancelled the stop"), "{change:?}");
    is_back();
    assert!(s.desktop_quit().is_empty());
    assert_eq!(state(), State::Serving);
    done(&s, &s.stop(Kind::Stop, "app", true, None).unwrap());
    assert!(t.join().unwrap().is_err());
    // The next supervisor says it too.
    let next = h.supervisor();
    assert_eq!(instance(&next, "app").owner_change, Some(change));
    next.shutdown(true).unwrap();
    // Whoever brings it back starts it, and there is nothing to explain any more.
    is_back();
    done(&s, &s.start("app", None, None, StartedBy::Desktop).unwrap());
    assert_eq!((instance(&s, "app").started_by, instance(&s, "app").owner_change), (StartedBy::Desktop, None));
    s.shutdown(true).unwrap();
}

/// What an earlier supervisor left, and of which less is known than usual.
#[test]
fn an_orphan_that_cannot_be_known_can_be_taken_off_the_list() {
    let mut h = Home::new();
    (h.limits.orphan_wait, h.limits.health_poll_serving) = (Duration::from_millis(100), Duration::from_millis(200));
    h.profile("a", json!({"ignore_parent": true}), json!({}));
    let first = h.supervisor();
    let (a, b, c) = (serving(&first, "a"), serving_as(&first, "b", "a"), serving_as(&first, "c", "a"));
    let _ends = [&a, &b, &c].map(|i| Ends::with_the_test(i.pid.unwrap()));
    // When `b` started was not found out then.
    let mut r: Value = serde_json::from_str(&std::fs::read_to_string(h.paths.managed()).unwrap()).unwrap();
    let all = r["instances"].as_array_mut().unwrap();
    all.iter_mut().find(|i| i["name"] == json!("b")).unwrap()["process_start"] = Value::Null;
    std::fs::write(h.paths.managed(), r.to_string()).unwrap();
    let second = h.supervisor();

    let i = instance(&second, "b");
    let f = i.failure.unwrap();
    assert!(f.code == Code::Orphan && f.message.contains("was not recorded") && i.pid == b.pid, "{f:?}");
    let not_yet = second.remove("b").unwrap_err();
    assert_eq!(not_yet.code, Code::Busy, "it may run, so a stop is tried first");
    let e = done(&second, &second.stop(Kind::Stop, "b", true, None).unwrap()).error.unwrap();
    assert!(e.code == Code::Orphan && e.message.contains("remove b from the list"), "{e}");
    assert!(alive(b.pid.unwrap()), "it may be another process, so it is sent nothing");
    second.remove("b").unwrap();
    assert!(second.instances().unwrap().iter().all(|i| i.name != "b"));

    // One that ends by itself is not said to run still.
    let was = instance(&second, "c").failure.unwrap();
    assert!(was.code == Code::Orphan && was.message.contains("still runs"));
    assert!(guard::tool("kill").args(["-9", &c.pid.unwrap().to_string()]).status().unwrap().success());
    until("it is seen", S5, || instance(&second, "c").state == State::Stopped);
    let i = instance(&second, "c");
    assert_eq!((i.failure.unwrap().code, i.pid, i.port), (Code::SupervisorEnded, None, None));
    second.remove("c").unwrap();

    // One that is known is not removed while it runs.
    assert_eq!(second.remove("a").unwrap_err().code, Code::Busy);
    second.shutdown(true).unwrap();
    assert!(!alive(a.pid.unwrap()));
    first.shutdown(true).unwrap();
}

/// No keeper polls an orphan. A stop asks it, and waits like for any other.
#[test]
fn an_orphans_turn_is_waited_for_too() {
    let mut h = Home::new();
    h.limits.orphan_wait = Duration::from_millis(100);
    h.profile("a", json!({"ignore_parent": true}), json!({}));
    let first = h.supervisor();
    let (a, b) = (serving(&first, "a"), serving_as(&first, "b", "a"));
    let _ends = [Ends::with_the_test(a.pid.unwrap()), Ends::with_the_test(b.pid.unwrap())];
    let second = h.supervisor();
    let t = turn(a.port.unwrap(), 2500);
    let e = done(&second, &second.stop(Kind::Stop, "a", false, Some(Duration::from_millis(300))).unwrap()).error.unwrap();
    assert_eq!(e.code, Code::DrainTimeout);
    let f = instance(&second, "a").failure.unwrap();
    assert!(f.code == Code::Orphan && f.message.contains("can be used and stopped"), "{f:?}");
    let o = done(&second, &second.stop(Kind::Stop, "a", false, None).unwrap());
    assert_eq!(o.phase, Phase::Done, "{:?}", o.error);
    assert!(t.join().unwrap().unwrap().contains("stop"), "the turn ended by itself");
    assert!(!alive(a.pid.unwrap()));
    // One that answers nobody has no turn that could be waited for.
    let _ = dojo_runner::http::request(([127, 0, 0, 1], b.port.unwrap()).into(), "GET", "/hang", Duration::from_secs(5));
    let o = done(&second, &second.stop(Kind::Stop, "b", false, None).unwrap());
    assert!(o.phase == Phase::Done && !alive(b.pid.unwrap()), "{:?}", o.error);
    second.shutdown(true).unwrap();
    first.shutdown(true).unwrap();
}

/// Something answers at the port for a moment, and it is not a Runner that says it is another process.
#[test]
fn a_strange_answer_during_the_load_ends_nothing() {
    let h = Home::new();
    h.profile("a", json!({"load_ms": 2500}), json!({}));
    let s = h.supervisor();
    let op = s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
    until("loading", S5, || instance(&s, "a").state == State::Starting);
    let l = TcpListener::bind(("127.0.0.1", instance(&s, "a").port.unwrap())).unwrap();
    l.set_nonblocking(true).unwrap();
    let (end, mut asked) = (Instant::now() + Duration::from_millis(1800), 0);
    while Instant::now() < end {
        if let Ok((mut c, _)) = l.accept() {
            use std::io::{Read, Write};
            c.set_nonblocking(false).unwrap();
            let mut head = [0; 2048];
            let n = c.read(&mut head).unwrap_or(0);
            let health = head[..n].starts_with(b"GET /health");
            // An error, something without sense, and a Runner that does not say which process it is.
            let (code, body) = match (health, asked % 3) {
                (true, _) => (200, r#"{"status":"ok","active_requests":0,"load_generation":1}"#),
                (_, 0) => (503, "{}"),
                (_, 1) => (200, "[]"),
                _ => (200, r#"{"object":"runner.capabilities","version":"1.25.1","slots":1}"#),
            };
            asked += !health as usize;
            let _ = write!(c, "HTTP/1.1 {code} x\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
        }
        std::thread::sleep(Duration::from_millis(5));
    }
    drop(l);
    assert!(asked >= 3 && instance(&s, "a").state == State::Starting, "{asked}");
    let o = done(&s, &op);
    assert_eq!((o.phase, instance(&s, "a").state), (Phase::Done, State::Serving), "{:?}", o.error);
    s.shutdown(true).unwrap();
}

/// A start that was on its way when the app quit comes after the sweep. Nothing would end it any more.
#[test]
fn an_app_that_has_quit_starts_nothing() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    s.desktop_came();
    s.desktop_quit();
    assert_eq!(s.start("late", Some("a"), None, StartedBy::Desktop).unwrap_err().code, Code::Cancelled);
    assert!(s.instances().unwrap().is_empty());
    s.shutdown(true).unwrap();
}

/// Whoever acts the moment a state is shown is not told that the instance is busy with what brought it there.
#[test]
fn a_state_that_is_shown_can_be_acted_on() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    // No pause between two looks: the moment after a change is what this is about.
    let shown = |state, not_pid| {
        let end = Instant::now() + Duration::from_secs(20);
        loop {
            let i = instance(&s, "a");
            if i.state == state && i.pid != not_pid {
                return i.pid;
            }
            assert!(Instant::now() < end, "never {state:?}");
        }
    };
    let none = Some(0);
    for _ in 0..5 {
        s.start("a", Some("a"), None, StartedBy::Cli).unwrap();
        let first = shown(State::Serving, none);
        s.stop(Kind::Restart, "a", true, None).unwrap();
        shown(State::Serving, first);
        s.stop(Kind::Stop, "a", true, None).unwrap();
        shown(State::Stopped, none);
    }
    h.profile("a", json!({"fail": "error: no"}), json!({}));
    let first = s.start("a", None, None, StartedBy::Cli).unwrap();
    shown(State::Failed, none);
    assert_ne!(s.start("a", None, None, StartedBy::Cli).unwrap().operation_id, first.operation_id, "a new try, and not the old one");
    s.shutdown(true).unwrap();
}

#[test]
fn a_shutdown_asks_first() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let pid = serving(&s, "a").pid.unwrap();
    let e = s.shutdown(false).unwrap_err();
    assert_eq!((e.code, &e.details["instances"]), (Code::Busy, &json!(["a"])));
    assert_eq!(serving(&s, "a").pid, Some(pid), "it takes work as before");
    s.shutdown(true).unwrap();
    assert!(!alive(pid));
    let e = s.start("a", None, None, StartedBy::Cli).unwrap_err();
    assert_eq!((e.code, e.retryable), (Code::Busy, true));
}

#[test]
fn it_ends_by_itself_when_nobody_needs_it() {
    let mut h = Home::new();
    h.limits.supervisor_idle_exit = Duration::from_millis(500);
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    serving(&s, "a");
    std::thread::sleep(Duration::from_millis(1200));
    assert!(!s.is_over(), "an instance runs");
    s.client_came();
    done(&s, &s.stop(Kind::Stop, "a", true, None).unwrap());
    std::thread::sleep(Duration::from_millis(1200));
    assert!(!s.is_over(), "a client is there");
    s.client_left(false);
    until("it ends", S5, || s.is_over());
}

#[test]
fn what_cannot_start_says_why_and_starts_nothing() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    h.profile_for("gone", &h.dir.path().join("gone.gguf"), json!({}));
    let s = h.supervisor();
    let refused = |name: &str, profile| s.start(name, profile, None, StartedBy::Cli).unwrap_err().code;
    assert_eq!(refused("new", None), Code::InvalidRequest);
    assert_eq!(refused("new", Some("none")), Code::NotFound);
    assert_eq!(refused("../x", Some("a")), Code::InvalidRequest);
    assert!(s.instances().unwrap().is_empty(), "a refused request leaves no instance behind");
    let failed = |name: &str| {
        let e = done(&s, &s.start(name, Some(name), None, StartedBy::Cli).unwrap()).error.unwrap();
        let i = instance(&s, name);
        assert_eq!((i.state, i.pid, i.failure.unwrap().code), (State::Failed, None, e.code));
        e.code
    };
    assert_eq!(failed("gone"), Code::ModelNotFound);
    let version = h.paths.versions().join("1.25.1");
    std::fs::write(version.join("version"), "1.24.9").unwrap();
    assert_eq!(failed("a"), Code::BinaryTooOld);
    std::fs::remove_dir_all(version).unwrap();
    std::fs::write(h.paths.runner.join("selected"), "1.25.1").unwrap();
    assert_eq!(failed("a"), Code::NoBinary);
}

/// `stop i-1a27caf6627-1` is for the one with that id, whatever somebody calls another.
#[test]
fn a_name_is_never_taken_for_an_id() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let id = serving(&s, "a").instance_id;
    for name in [id.as_str(), "op-1a27caf6627-3", "h-1-1", "e-1a27caf6627-12"] {
        assert_eq!(s.start(name, Some("a"), None, StartedBy::Cli).unwrap_err().code, Code::InvalidRequest, "{name}");
        assert_eq!(s.endpoint_add("http://127.0.0.1:9", Some(name)).unwrap_err().code, Code::InvalidRequest, "{name}");
    }
    for name in ["i-am-here", "e-2", "h-100-b-200"] {
        done(&s, &s.start(name, Some("a"), None, StartedBy::Cli).unwrap());
    }
    s.shutdown(true).unwrap();
    s.end();
    // Records from before that rule, with the confusing one first.
    let mut all: Value = serde_json::from_str(&std::fs::read_to_string(h.paths.managed()).unwrap()).unwrap();
    let list = all["instances"].as_array_mut().unwrap();
    list.retain(|i| i["name"] == json!("a") || i["name"] == json!("e-2"));
    list.sort_by_key(|i| i["name"] == json!("a"));
    list[0]["name"] = json!(id);
    let (other, text) = (list[0]["instance_id"].as_str().unwrap().to_string(), all.to_string());
    std::fs::write(h.paths.managed(), text).unwrap();
    let s = h.supervisor();
    let op = s.stop(Kind::Restart, &id, true, None).unwrap();
    assert_eq!((op.target.as_str(), done(&s, &op).phase), (id.as_str(), Phase::Done));
    assert_eq!(instance(&s, "a").state, State::Serving);
    s.remove(&other).unwrap();
    assert_eq!(s.instances().unwrap().len(), 1);
    s.shutdown(true).unwrap();
}

#[test]
fn what_changed_since_the_start_is_shown() {
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    assert_eq!(serving(&s, "a").restart_needed, Vec::<String>::new());
    // Another name and another revision, and the same server.
    let file = h.paths.profiles().join("a.json");
    let mut p: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
    (p["name"], p["revision"]) = (json!("My helper"), json!(7));
    std::fs::write(&file, p.to_string()).unwrap();
    assert_eq!(instance(&s, "a").restart_needed, Vec::<String>::new());
    h.profile("a", json!({}), json!({"context": {"mode": "fixed", "tokens": 2048}}));
    let newer = h.paths.versions().join("1.26.0");
    std::fs::create_dir_all(&newer).unwrap();
    std::fs::copy(fake_runner(), newer.join("runner")).unwrap();
    assert_eq!(instance(&s, "a").restart_needed, ["version", "profile"]);
    done(&s, &s.stop(Kind::Restart, "a", false, None).unwrap());
    let i = instance(&s, "a");
    assert_eq!((i.restart_needed.len(), i.context), (0, Some(2048)));
    s.shutdown(true).unwrap();
}

#[test]
fn the_limits_are_the_designs() {
    let l = Limits::default();
    assert_eq!((l.supervisor_idle_exit.as_secs(), l.desktop_grace.as_secs(), l.stop_kill_after.as_secs()), (600, 30, 12));
    assert_eq!((l.health_poll_starting.as_millis(), l.drain_timeout_default.as_secs(), l.orphan_wait.as_secs()), (250, 600, 5));
    assert_eq!((l.log_cap, l.log_keep, l.ports_managed), (8 << 20, 5, 18200..=18299));
}

#[test]
fn profiles_are_serialized_and_an_instance_keeps_its_profile() {
    use dojo_runner::profiles::Request;
    let h = Home::new();
    h.profile("a", json!({}), json!({}));
    let s = h.supervisor();
    let get = || s.profile_request(Request::Get { profile_id: "a".into() }).unwrap();
    let original = get();
    let answers = std::thread::scope(|scope| {
        let run = |slots| {
            let client = s.clone();
            let mut profile = original.clone();
            scope.spawn(move || {
                profile["server"]["slots"] = json!(slots);
                client.profile_request(Request::Save { profile, base_revision: Some(0) })
            })
        };
        let a = run(1);
        let b = run(2);
        [a.join().unwrap(), b.join().unwrap()]
    });
    let mut updates = answers.iter().filter_map(|r| r.as_ref().ok());
    assert_eq!(updates.next(), Some(&get()));
    assert_eq!(updates.next(), None);
    assert_eq!(answers.iter().find_map(|r| r.as_ref().err()).unwrap().code, Code::ProfileConflict);
    let port = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let op = s.start("work", Some("a"), Some(port), StartedBy::Cli).unwrap();
    assert_eq!(done(&s, &op).phase, Phase::Done);
    let delete = || s.profile_request(Request::Delete { profile_id: "a".into() });
    assert_eq!(delete().unwrap_err().code, Code::ProfileInUse);
    let before = instance(&s, "work");
    s.profile_request(Request::Set { profile_id: "a".into(), changes: vec!["server.kv=q8".into()] }).unwrap();
    assert_eq!(instance(&s, "work").restart_needed, ["profile"]);
    assert_eq!(instance(&s, "work").pid, before.pid);
    done(&s, &s.stop(Kind::Stop, "work", true, None).unwrap());
    assert_eq!(delete().unwrap_err().code, Code::ProfileInUse);
    s.remove("work").unwrap();
    delete().unwrap();
    assert!(!h.paths.profiles().join("a.json").exists());
}

#[test]
fn two_harnesses_share_a_start_and_role_changes_leave_them_running() {
    use dojo_runner::roles::{Harness, Request, Resolve, Role};
    let mut h = Home::new();
    h.profile("one", json!({"load_ms":400,"tool_protocol":"qwen3_xml"}), json!({}));
    h.profile("two", json!({}), json!({}));
    let port = TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    h.limits.ports_managed = port..=port;
    let s = h.supervisor();
    let bind = |role, id: &str| {
        s.role_request(Request::Set { role, profile_id: Some(id.into()), endpoint_id: None, base_revision: None }).unwrap()
    };
    bind(Role::Primary, "one");
    s.role_request(Request::Default { role: Role::Helper, harness: Harness::Deshi, base_revision: None }).unwrap();
    let resolve = |harness| s.resolve_role(Resolve { base_revision: None, role: None, harness: Some(harness) }, StartedBy::Cli).unwrap();
    let (a, b) = std::thread::scope(|scope| {
        let first = scope.spawn(|| resolve(Harness::Pi));
        let second = resolve(Harness::Deshi);
        (first.join().unwrap(), second)
    });
    assert_eq!(b["role"], "helper");
    assert_eq!(b["effective_role"], "primary");
    assert!(a["url"].is_null() && b["url"].is_null());
    assert_eq!(a["instance_id"], b["instance_id"]);
    assert_eq!(a["wait"], b["wait"]);
    assert_eq!(s.operation(a["wait"].as_str().unwrap(), true).unwrap().phase, Phase::Done);
    assert_eq!(a["instance_id"], instance(&s, "one").instance_id);
    let running = resolve(Harness::Pi);
    assert!(running["url"].is_string() && running["wait"].is_null());
    bind(Role::Helper, "one");
    let helper = resolve(Harness::Deshi);
    assert_eq!(helper["effective_role"], "helper");
    assert_eq!(helper["target"]["tool_protocol"], "qwen3_xml");
    assert_eq!(running["url"], helper["url"]);
    let pid = instance(&s, "one").pid;
    s.client_came();
    s.desktop_came();
    let clicked = Resolve { role: Some(Role::Primary), harness: None, base_revision: helper["revision"].as_u64() };
    assert!(clicked.base_revision.is_some());
    bind(Role::Primary, "two");
    assert_eq!(s.resolve_role(clicked, StartedBy::Desktop).unwrap_err().code, Code::RoleConflict);
    assert!(s.desktop_quit().is_empty());
    s.client_left(false);
    assert_eq!(s.instances().unwrap().len(), 1);
    assert_eq!(instance(&s, "one").pid, pid);
    assert_eq!(resolve(Harness::Deshi)["url"], running["url"]);
    let pause = s.pause("one", false).unwrap();
    let blocked =
        || s.resolve_role(Resolve { base_revision: None, role: Some(Role::Helper), harness: None }, StartedBy::Cli).unwrap_err().code;
    assert_eq!(blocked(), Code::RolePaused);
    assert_eq!(done(&s, &pause).phase, Phase::Done);
    assert_eq!(blocked(), Code::RolePaused);
    assert_eq!(instance(&s, "one").pid, None);
    assert_eq!(done(&s, &s.resume("one", StartedBy::Cli).unwrap()).phase, Phase::Done);
    assert_eq!(resolve(Harness::Deshi)["url"], running["url"]);
    done(&s, &s.stop(Kind::Stop, "one", true, None).unwrap());
}
