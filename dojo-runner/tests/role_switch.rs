//! A role switch when both servers do not fit at once (`role.switch`), with the stand-in Runner in the test's own
//! home. The app is played by `desktop_came` and `desktop_quit`.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::roles::{Request, Resolve, Role};
use dojo_runner::supervisor::{Supervisor, SwitchAsk};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

fn set(s: &Arc<Supervisor>, role: Role, profile: &str) {
    s.role_request(Request::Set { role, profile_id: Some(profile.into()), endpoint_id: None, base_revision: None }).unwrap();
}

fn revision(s: &Arc<Supervisor>) -> u64 {
    s.status().unwrap()["roles"]["revision"].as_u64().unwrap()
}

fn primary_profile(s: &Arc<Supervisor>) -> Value {
    s.status().unwrap()["roles"]["roles"]["primary"]["profile_id"].clone()
}

/// Primary started by the app, as the app starts it: by resolving the role.
fn app_primary(s: &Arc<Supervisor>) -> Instance {
    let a = s.resolve_role(Resolve { base_revision: None, role: Some(Role::Primary), harness: None }, StartedBy::Desktop).unwrap();
    let op = s.operation(a["wait"].as_str().expect("a start"), true).unwrap();
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    s.instances().unwrap().into_iter().find(|i| Some(i.instance_id.as_str()) == a["instance_id"].as_str()).unwrap()
}

fn ask(profile: &str) -> SwitchAsk {
    serde_json::from_value(json!({"role": "primary", "profile_id": profile})).unwrap()
}

fn home(old: Value, new: Value) -> (Home, Arc<Supervisor>) {
    let h = Home::new();
    h.profile("small", old, json!({}));
    h.profile("big", new, json!({}));
    let s = h.supervisor();
    s.desktop_came();
    set(&s, Role::Primary, "small");
    (h, s)
}

fn by_id(s: &Arc<Supervisor>, id: &str) -> Instance {
    s.instances().unwrap().into_iter().find(|i| i.instance_id == id).unwrap_or_else(|| panic!("no instance {id}"))
}

fn phase_of(s: &Arc<Supervisor>, op: &Operation) -> Operation {
    s.operation(&op.operation_id, false).unwrap()
}

/// The old one stops only after its panes and its turns; the new one starts; the role changes then.
#[test]
fn a_switch_waits_for_the_panes_and_the_turns_and_then_changes_the_role() {
    let (_h, s) = home(json!({}), json!({}));
    let old = app_primary(&s);
    let rev = revision(&s);
    s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
    let asked: SwitchAsk = serde_json::from_value(json!({"role": "primary", "profile_id": "big", "base_revision": rev,
        "instance_id": old.instance_id, "profile_revision": 0}))
    .unwrap();
    let op = s.role_switch(asked, StartedBy::Desktop).unwrap();
    assert_eq!((op.kind, op.target.as_str()), (Kind::Switch, "primary"));
    until("it waits for the pane", Duration::from_secs(5), || phase_of(&s, &op).waiting_for == ["pi-1"]);
    assert_eq!(phase_of(&s, &op).phase, Phase::Waiting);
    assert_eq!(s.status().unwrap()["instances"][0]["busy_panes"], json!(["pi-1"]), "status names the pane");
    // Meanwhile nothing else acts on the role or its servers.
    let r = s.resolve_role(Resolve { base_revision: None, role: Some(Role::Primary), harness: None }, StartedBy::Cli).unwrap();
    assert_eq!((&r["wait"], &r["url"]), (&json!(op.operation_id), &Value::Null), "{r}");
    let busy = |e: ApiError| e.code == Code::Busy;
    assert!(busy(s.stop(Kind::Stop, &old.name, true, None).unwrap_err()));
    assert!(busy(s.start(&old.name, Some("small"), None, StartedBy::Cli).unwrap_err()));
    assert!(busy(s.start("big", Some("big"), None, StartedBy::Cli).unwrap_err()), "nor the new one's name");
    assert!(busy(
        s.role_request(Request::Set { role: Role::Helper, profile_id: Some("small".into()), endpoint_id: None, base_revision: None })
            .unwrap_err()
    ));
    assert!(busy(s.pause(&old.name, true).unwrap_err()));

    // The pane is idle; a turn runs. The old one waits for it.
    let t = turn(old.port.unwrap(), 800);
    s.set_busy_panes(&old.name, vec![]).unwrap();
    until("it drains the turn", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Draining);
    assert!(t.join().unwrap().unwrap().contains("\"finish_reason\":\"stop\""), "the turn ended by itself");
    let op = done(&s, &op);
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    let r = op.result.unwrap();
    assert_eq!(
        (&r["from"]["instance_id"], &r["from"]["port"], &r["rollback"]),
        (&json!(old.instance_id), &json!(old.port), &Value::Null),
        "{r}"
    );
    assert!(r.get("revision").is_none() && r["to"]["profile_revision"] == json!(0), "{r}");
    let new = by_id(&s, r["to"]["instance_id"].as_str().unwrap());
    assert_ne!(new.port, old.port, "the old port is kept for a restore until the switch ends");
    assert_eq!((new.profile.as_deref(), new.state.answers(), new.started_by), (Some("big"), true, StartedBy::Desktop));
    assert_eq!(instance(&s, &old.name).state, State::Stopped);
    assert_eq!((primary_profile(&s), revision(&s)), (json!("big"), rev + 1));
}

/// The new one does not start: the role stays, and the old one serves again on its own port.
#[test]
fn a_failed_start_restores_the_old_one_on_its_port() {
    let (_h, s) = home(json!({}), json!({"fail": "no room"}));
    let old = app_primary(&s);
    let rev = revision(&s);
    let op = done(&s, &s.role_switch(ask("big"), StartedBy::Desktop).unwrap());
    let e = op.error.clone().unwrap();
    assert_eq!(op.phase, Phase::Failed, "{e:?}");
    let sw = &e.details["switch"];
    assert_eq!((&sw["rollback"], &sw["restore_error"]), (&json!("restored"), &Value::Null), "{e:?}");
    let back = instance(&s, &old.name);
    assert_eq!((back.state.answers(), back.port, back.profile.as_deref()), (true, old.port, Some("small")), "on its old port");
    assert_eq!((primary_profile(&s), revision(&s)), (json!("small"), rev));
    let failed = by_id(&s, sw["to"]["instance_id"].as_str().unwrap());
    assert_eq!(failed.state, State::Failed, "the new one's failure stays to be read");
}

/// The restore fails too: the switch says so, with why, and the role stays.
#[test]
fn a_restore_that_fails_is_said_with_its_reason() {
    let (h, s) = home(json!({}), json!({"fail": "no room"}));
    let old = app_primary(&s);
    s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it waits", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Waiting);
    // The old model now fails to load, while its profile stays as it is.
    std::fs::write(h.dir.path().join("small.gguf"), json!({"fail": "broken now"}).to_string()).unwrap();
    s.set_busy_panes(&old.name, vec![]).unwrap();
    let op = done(&s, &op);
    let e = op.error.unwrap();
    let sw = &e.details["switch"];
    assert_eq!(sw["rollback"], json!("failed"), "{e:?}");
    assert!(sw["restore_error"]["message"].is_string(), "{e:?}");
    assert!(sw["restore_operation"].is_string());
    assert_eq!(primary_profile(&s), json!("small"));
}

/// Taken back while it waits: nothing is stopped and the role stays. Past the stop it is not taken back.
#[test]
fn a_switch_is_taken_back_before_the_stop_and_not_after() {
    let (_h, s) = home(json!({}), json!({"load_ms": 1500}));
    let old = app_primary(&s);
    s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it waits", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Waiting);
    s.cancel(&op.operation_id).unwrap();
    assert_eq!(done(&s, &op).phase, Phase::Cancelled);
    assert!(instance(&s, &old.name).state.answers());
    assert_eq!(primary_profile(&s), json!("small"));

    s.set_busy_panes(&old.name, vec![]).unwrap();
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it loads the new one", Duration::from_secs(10), || phase_of(&s, &op).phase == Phase::Loading);
    let e = s.cancel(&op.operation_id).unwrap_err();
    assert!(e.code == Code::Busy && e.message.contains("past the old server's stop"), "{e:?}");
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert_eq!(primary_profile(&s), json!("big"));
}

/// The app quits while the switch waits: it is taken back, nothing is switched, and the app's server stops as the
/// app's servers do.
#[test]
fn the_last_window_quitting_takes_a_waiting_switch_back() {
    let (_h, s) = home(json!({}), json!({}));
    let old = app_primary(&s);
    s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it waits", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Waiting);
    let stops = s.desktop_quit();
    assert_eq!(done(&s, &op).phase, Phase::Cancelled);
    assert_eq!(primary_profile(&s), json!("small"));
    // Stopping already stops answering. Wait for the process and its last record to settle before dropping the home.
    assert_eq!(stops.len(), 1);
    assert_eq!(done(&s, &stops[0]).phase, Phase::Done);
    let stopped = by_id(&s, &old.instance_id);
    assert_eq!((stopped.state, stopped.pid, stopped.operation_id), (State::Stopped, None, None));
    assert!(s.instances().unwrap().iter().all(|i| i.profile.as_deref() != Some("big")), "nothing new was started");
}

/// The app quits past the stop: what the switch starts for it is the app's, and nothing of the app runs on.
#[test]
fn the_last_window_quitting_past_the_stop_leaves_no_server_of_the_app() {
    let (_h, s) = home(json!({}), json!({"load_ms": 1500}));
    app_primary(&s);
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it loads the new one", Duration::from_secs(10), || phase_of(&s, &op).phase == Phase::Loading);
    let stops = s.desktop_quit();
    done(&s, &op);
    for stop in &stops {
        done(&s, stop);
    }
    until("no server of the app runs", Duration::from_secs(15), || {
        s.instances()
            .unwrap()
            .iter()
            .all(|i| matches!(i.state, State::Stopped | State::Failed) && i.pid.is_none() && i.operation_id.is_none())
    });
}

/// What a switch does not stop, and what the asker did not see, are refused before anything happens.
#[test]
fn what_a_switch_may_not_do_is_refused_at_once() {
    let (h, s) = home(json!({}), json!({}));
    // Started from a terminal.
    let op = done(&s, &s.start("mine", Some("small"), None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done);
    let e = s.role_switch(ask("big"), StartedBy::Desktop).unwrap_err();
    assert!(e.code == Code::InvalidRequest && e.message.contains("terminal"), "{e:?}");
    done(&s, &s.stop(Kind::Stop, "mine", true, None).unwrap());
    s.remove("mine").unwrap();

    let old = app_primary(&s);
    for (asked, code) in [
        (json!({"role": "primary", "profile_id": "big", "instance_id": "i-other"}), Code::RoleConflict),
        (json!({"role": "primary", "profile_id": "big", "profile_revision": 9}), Code::ProfileConflict),
        (json!({"role": "primary", "profile_id": "big", "base_revision": 99}), Code::RoleConflict),
        (json!({"role": "primary", "profile_id": "small"}), Code::InvalidRequest),
        (json!({"role": "primary", "profile_id": "nothing"}), Code::NotFound),
    ] {
        let e = s.role_switch(serde_json::from_value(asked.clone()).unwrap(), StartedBy::Desktop).unwrap_err();
        assert_eq!(e.code, code, "{asked}: {e:?}");
    }
    // Shared with the other role.
    set(&s, Role::Helper, "small");
    assert_eq!(s.role_switch(ask("big"), StartedBy::Desktop).unwrap_err().code, Code::Busy);
    s.role_request(Request::Clear { role: Role::Helper, base_revision: None }).unwrap();
    // Paused.
    done(&s, &s.pause(&old.name, true).unwrap());
    assert_eq!(s.role_switch(ask("big"), StartedBy::Desktop).unwrap_err().code, Code::Busy);
    done(&s, &s.resume(&old.name, StartedBy::Desktop).unwrap());
    // The local override is what Primary serves.
    let local = h.paths.local_folder().join("local");
    std::fs::create_dir_all(h.paths.local_folder()).unwrap();
    std::fs::write(&local, format!("file={}\n", h.dir.path().join("small.gguf").display())).unwrap();
    assert_eq!(s.role_switch(ask("big"), StartedBy::Desktop).unwrap_err().code, Code::InvalidRequest);
    std::fs::remove_file(&local).unwrap();
    // Nothing of it moved.
    assert!(instance(&s, &old.name).state.answers());
    assert_eq!(primary_profile(&s), json!("small"));
}

/// A role on an attached server switches without touching that server.
#[test]
fn a_role_on_an_attached_server_switches_and_the_server_is_not_touched() {
    let (h, s) = home(json!({}), json!({}));
    let e = s.endpoint_add(&format!("http://127.0.0.1:{}", h.limits.ports_managed.end()), Some("hand")).unwrap();
    s.role_request(Request::Set { role: Role::Primary, profile_id: None, endpoint_id: Some(e.endpoint_id.clone()), base_revision: None })
        .unwrap();
    let op = done(&s, &s.role_switch(ask("big"), StartedBy::Desktop).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert_eq!(op.result.unwrap()["from"], Value::Null);
    assert_eq!(primary_profile(&s), json!("big"));
    let after = s.status().unwrap()["endpoints"].clone();
    assert_eq!((&after[0]["endpoint_id"], &after[0]["url"]), (&json!(e.endpoint_id), &json!(e.url)));
}

/// A profile changed while the switch waited, the old one's or the new one's: nothing is stopped or switched.
#[test]
fn a_profile_changed_while_waiting_stops_nothing() {
    for which in ["small", "big"] {
        let (h, s) = home(json!({}), json!({}));
        let old = app_primary(&s);
        s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
        let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
        until("it waits", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Waiting);
        h.profile_for(which, &h.dir.path().join(format!("{which}.gguf")), json!({"slots": 2}));
        s.set_busy_panes(&old.name, vec![]).unwrap();
        let op = done(&s, &op);
        let e = op.error.unwrap();
        assert_eq!((op.phase, e.code), (Phase::Failed, Code::ProfileConflict), "{which}: {e:?}");
        assert!(instance(&s, &old.name).state.answers(), "{which}: the old one serves on");
        assert_eq!(primary_profile(&s), json!("small"));
    }
}

/// An old server that stops answering is not taken for idle: the switch ends, and nothing is stopped by it.
#[test]
fn a_failed_health_check_is_not_idle() {
    let (_h, s) = home(json!({}), json!({}));
    let old = app_primary(&s);
    s.set_busy_panes(&old.name, vec!["pi-1".into()]).unwrap();
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it waits", Duration::from_secs(5), || phase_of(&s, &op).phase == Phase::Waiting);
    let port = old.port.unwrap();
    std::thread::spawn(move || {
        let addr = ([127, 0, 0, 1], port).into();
        let _ = dojo_runner::http::request(addr, "GET", "/hang", Duration::from_secs(1));
    });
    s.set_busy_panes(&old.name, vec![]).unwrap();
    let op = done(&s, &op);
    let e = op.error.unwrap();
    assert!(e.code == Code::Unreachable && e.message.contains("not taken for idle"), "{e:?}");
    assert!(op.result.is_none());
    assert_eq!(primary_profile(&s), json!("small"));
    assert!(s.instances().unwrap().iter().all(|i| i.profile.as_deref() != Some("big")), "nothing new was started");
}

/// The role cannot be saved: the new one does not serve on in its place, and the restore of the old one is tried
/// and said.
#[test]
fn a_role_that_cannot_be_saved_leaves_no_new_one_serving() {
    use std::os::unix::fs::PermissionsExt;
    let (h, s) = home(json!({}), json!({"load_ms": 1500}));
    app_primary(&s);
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("the new one runs", Duration::from_secs(10), || instance_named(&s, "big").is_some_and(|i| i.pid.is_some()));
    let folder = h.paths.runner.clone();
    std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o500)).unwrap();
    let op = done(&s, &op);
    std::fs::set_permissions(&folder, std::fs::Permissions::from_mode(0o700)).unwrap();
    let e = op.error.unwrap();
    let sw = &e.details["switch"];
    assert!(sw["role_error"]["message"].is_string(), "{e:?}");
    assert!(matches!(sw["rollback"].as_str(), Some("restored" | "failed")), "{e:?}");
    assert!(!instance(&s, "big").state.answers(), "the new one does not serve on");
    assert_eq!(primary_profile(&s), json!("small"));
}

fn instance_named(s: &Arc<Supervisor>, name: &str) -> Option<Instance> {
    s.instances().unwrap().into_iter().find(|i| i.name == name)
}

/// Runner's version is asked slowly from here on, and the test learns when it is asked.
fn slow_version(h: &Home) -> std::path::PathBuf {
    let slow = h.paths.versions().join("1.25.1/version_ms");
    std::fs::write(&slow, "1500").unwrap();
    let asked = h.paths.versions().join("1.25.1/version_asked");
    let _ = std::fs::remove_file(&asked);
    asked
}

/// The new profile changes while its server is being launched: it is not started as something else. The switch
/// fails, and the old one is back.
#[test]
fn a_new_profile_changed_during_its_launch_is_not_started() {
    let (h, s) = home(json!({}), json!({}));
    let old = app_primary(&s);
    let asked = slow_version(&h);
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("the new one is launched", Duration::from_secs(10), || asked.exists());
    h.profile_for("big", &h.dir.path().join("big.gguf"), json!({"slots": 2}));
    let op = done(&s, &op);
    let e = op.error.unwrap();
    assert_eq!((op.phase, e.code), (Phase::Failed, Code::ProfileConflict), "{e:?}");
    assert_eq!((&e.details["switch"]["rollback"], &e.details["switch"]["role_error"]), (&json!("restored"), &Value::Null), "{e:?}");
    // Refused at its launch: Runner never ran with the changed profile, not even for a moment.
    assert!(!h.dir.path().join("big.gguf.env").exists(), "the changed profile was started");
    assert!(s.instances().unwrap().iter().all(|i| i.profile.as_deref() != Some("big") || !i.state.answers()));
    assert_eq!((instance(&s, &old.name).state.answers(), primary_profile(&s)), (true, json!("small")));
}

/// The old profile changes while it is being restored: nothing else is started, and the restore is said to have
/// failed, not to have restored.
#[test]
fn an_old_profile_changed_during_its_restore_is_not_restored_as_something_else() {
    let (h, s) = home(json!({}), json!({"fail": "no room"}));
    let old = app_primary(&s);
    let asked = slow_version(&h);
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("the new one is launched", Duration::from_secs(10), || asked.exists());
    std::fs::remove_file(&asked).unwrap();
    until("the old one is launched again", Duration::from_secs(15), || asked.exists());
    h.profile_for("small", &h.dir.path().join("small.gguf"), json!({"slots": 2}));
    let op = done(&s, &op);
    let e = op.error.unwrap();
    let sw = &e.details["switch"];
    assert_eq!((&sw["rollback"], &sw["restore_error"]["code"]), (&json!("failed"), &json!("profile_conflict")), "{e:?}");
    assert!(!instance(&s, &old.name).state.answers(), "nothing was started in its place");
    assert_eq!(primary_profile(&s), json!("small"));
}

/// A switch asked from a terminal that fails gives the old server back to the app that had it.
#[test]
fn a_failed_switch_from_a_terminal_keeps_the_old_server_the_apps() {
    let (_h, s) = home(json!({}), json!({"fail": "no room"}));
    let old = app_primary(&s);
    let op = done(&s, &s.role_switch(ask("big"), StartedBy::Cli).unwrap());
    assert_eq!(op.error.unwrap().details["switch"]["rollback"], json!("restored"));
    let back = instance(&s, &old.name);
    assert_eq!((back.state.answers(), back.started_by), (true, StartedBy::Desktop));
}

/// The switch's own operations are its own: an outside cancel of its start is refused.
#[test]
fn the_switchs_own_operations_are_not_cancelled_from_outside() {
    let (_h, s) = home(json!({}), json!({"load_ms": 1500}));
    app_primary(&s);
    let op = s.role_switch(ask("big"), StartedBy::Desktop).unwrap();
    until("it loads the new one", Duration::from_secs(10), || phase_of(&s, &op).phase == Phase::Loading);
    let start = || {
        s.status().unwrap()["operations"]
            .as_array()
            .unwrap()
            .iter()
            .find(|o| o["kind"] == "start" && o["phase"] != "done" && o["phase"] != "failed")
            .cloned()
    };
    until("its start is listed", Duration::from_secs(5), || start().is_some());
    let child = start().unwrap()["operation_id"].as_str().unwrap().to_string();
    let e = s.cancel(&child).unwrap_err();
    assert!(e.code == Code::Busy && e.message.contains("owns this operation"), "{e:?}");
    assert_eq!(done(&s, &op).phase, Phase::Done);
    assert_eq!(primary_profile(&s), json!("big"));
}

/// The server's process as it was shown: one started again since is not it.
#[test]
fn a_server_started_again_since_it_was_shown_is_not_switched() {
    let (_h, s) = home(json!({}), json!({}));
    let old = app_primary(&s);
    let asked: SwitchAsk = serde_json::from_value(json!({"role": "primary", "profile_id": "big", "instance_id": old.instance_id,
        "previous_started_at": "2000-01-01T00:00:00.000Z"}))
    .unwrap();
    assert_eq!(s.role_switch(asked, StartedBy::Desktop).unwrap_err().code, Code::RoleConflict);
    let asked: SwitchAsk = serde_json::from_value(json!({"role": "primary", "profile_id": "big", "instance_id": old.instance_id,
        "previous_started_at": old.started_at}))
    .unwrap();
    assert_eq!(done(&s, &s.role_switch(asked, StartedBy::Desktop).unwrap()).phase, Phase::Done);
}
