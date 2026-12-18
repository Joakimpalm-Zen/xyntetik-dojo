//! An app's server that a role change left, retired when its last role and pane have gone: with the stand-in
//! Runner in the test's own home. Windows are played by `desktop_came`, `client_left_conn` and `pane_use`.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::roles::{Harness, Request, Resolve, Role};
use dojo_runner::supervisor::Supervisor;
use dojo_runner::telemetry::PaneUseParams;
use serde_json::json;
use std::sync::Arc;
use std::time::Duration;

/// The reconnect interval, short for a test.
const GRACE: Duration = Duration::from_millis(800);

/// Ends the supervisor before the test's home goes, so that nothing is still written into a folder being removed.
struct Ends(Arc<Supervisor>);

impl Drop for Ends {
    fn drop(&mut self) {
        let _ = self.0.shutdown(true);
        self.0.end();
    }
}

fn home() -> (Home, Arc<Supervisor>, Ends) {
    let mut h = Home::new();
    h.limits.desktop_grace = GRACE;
    h.profile("a", json!({}), json!({}));
    h.profile("b", json!({}), json!({}));
    let s = h.supervisor();
    let ends = Ends(s.clone());
    (h, s, ends)
}

fn set(s: &Arc<Supervisor>, role: Role, profile: &str) {
    s.role_request(Request::Set { role, profile_id: Some(profile.into()), endpoint_id: None, base_revision: None }).unwrap();
}

/// The app's server for Primary, as the app starts it.
fn app_primary(s: &Arc<Supervisor>) -> Instance {
    let a = s.resolve_role(Resolve { base_revision: None, role: Some(Role::Primary), harness: None }, StartedBy::Desktop).unwrap();
    let op = s.operation(a["wait"].as_str().expect("a start"), true).unwrap();
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    s.instances().unwrap().into_iter().find(|i| Some(i.instance_id.as_str()) == a["instance_id"].as_str()).unwrap()
}

/// A window of the app comes, as a connection that says it is the app.
fn window(s: &Arc<Supervisor>) {
    s.client_came();
    s.desktop_came();
}

/// A window's connection ends: its panes go with it.
fn window_left(s: &Arc<Supervisor>, conn: u64) {
    s.client_left_conn(true, conn);
}

fn pane(s: &Arc<Supervisor>, conn: u64, id: &str, on: &Instance, busy: bool) {
    let p = PaneUseParams {
        pane_id: id.into(),
        pane_name: format!("{id}-name"),
        harness: Harness::Pi,
        role: Role::Primary,
        instance_id: Some(on.instance_id.clone()),
        endpoint_id: None,
        busy,
    };
    s.pane_use(conn, p).unwrap();
}

fn now(s: &Arc<Supervisor>, i: &Instance) -> Instance {
    s.instances().unwrap().into_iter().find(|x| x.instance_id == i.instance_id).unwrap()
}

fn events(h: &Home) -> String {
    std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default()
}

/// Its role moved off its profile and no pane uses it: after the reconnect interval it stops after its turns.
#[test]
fn a_displaced_server_with_no_pane_stops_after_the_interval() {
    let (h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    assert!(now(&s, &old).displaced_since.is_some(), "it is marked");
    assert!(now(&s, &old).state.answers(), "not at once");
    until("it is retired", Duration::from_secs(10), || now(&s, &old).state == State::Stopped);
    assert!(events(&h).contains("instance_retiring"));
}

/// A pane that uses it, idle or not, from any window, keeps it. A window that drops and comes back with its panes
/// inside the interval keeps it too.
#[test]
fn a_pane_of_any_window_keeps_it_and_a_quick_reconnect_does_too() {
    let (_h, s, _ends) = home();
    window(&s);
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    pane(&s, 1, "p1", &old, false);
    pane(&s, 2, "p2", &old, false);
    set(&s, Role::Primary, "b");
    std::thread::sleep(GRACE * 3);
    assert!(now(&s, &old).state.answers(), "idle panes keep it");
    // The first window goes; the second keeps it.
    window_left(&s, 1);
    std::thread::sleep(GRACE * 3);
    assert!(now(&s, &old).state.answers(), "a pane of the other window keeps it");
    // The second window drops and comes back with its pane, inside the interval.
    window_left(&s, 2);
    std::thread::sleep(GRACE / 4);
    window(&s);
    pane(&s, 3, "p2", &old, false);
    std::thread::sleep(GRACE * 3);
    assert!(now(&s, &old).state.answers(), "a replayed registration keeps it");
    s.pane_release(3, "p2").unwrap();
    until("it is retired once its last pane is gone", Duration::from_secs(10), || now(&s, &old).state == State::Stopped);
}

/// While the app may come back (its loss grace), nothing is retired; after it the app's servers stop as before, by
/// the loss rule, not as a retirement.
#[test]
fn nothing_is_retired_while_the_app_may_come_back() {
    let (h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    // Quiet already for half an interval when the app goes: a retirement would come before the loss rule.
    std::thread::sleep(GRACE / 2);
    window_left(&s, 0);
    until("the loss rule stops it", Duration::from_secs(15), || now(&s, &old).state == State::Stopped);
    assert!(!events(&h).contains("instance_retiring"), "the app's loss stopped it, not a retirement");
}

/// A role that binds its profile again takes the mark back, and it serves on.
#[test]
fn a_role_that_comes_back_keeps_it() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    assert!(now(&s, &old).displaced_since.is_some());
    set(&s, Role::Helper, "a");
    std::thread::sleep(GRACE * 3);
    let i = now(&s, &old);
    assert!(i.state.answers() && i.displaced_since.is_none(), "{i:?}");
}

/// What is not the app's, a paused server and a profile with two servers are never marked.
#[test]
fn what_is_not_the_apps_or_not_certain_is_never_marked() {
    let (h, s, _ends) = home();
    window(&s);
    // Started from a terminal.
    let op = done(&s, &s.start("mine", Some("a"), None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done);
    set(&s, Role::Primary, "a");
    set(&s, Role::Primary, "b");
    assert!(instance(&s, "mine").displaced_since.is_none());
    done(&s, &s.stop(Kind::Stop, "mine", true, None).unwrap());
    s.remove("mine").unwrap();
    // Paused.
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    done(&s, &s.pause(&old.name, true).unwrap());
    set(&s, Role::Primary, "b");
    assert!(now(&s, &old).displaced_since.is_none());
    done(&s, &s.resume(&old.name, StartedBy::Desktop).unwrap());
    // Two servers of the profile.
    set(&s, Role::Primary, "a");
    let op = done(&s, &s.start("second", Some("a"), None, StartedBy::Desktop).unwrap());
    assert_eq!(op.phase, Phase::Done);
    set(&s, Role::Primary, "b");
    assert!(now(&s, &old).displaced_since.is_none() && instance(&s, "second").displaced_since.is_none());
    assert!(events(&h).contains("instance_not_displaced"));
    std::thread::sleep(GRACE * 3);
    assert!(now(&s, &old).state.answers() && instance(&s, "second").state.answers());
}

/// The retirement waits for a turn that runs, and stops the server after it. A pane that comes during the wait
/// takes it back, with no change of owner.
#[test]
fn a_retirement_waits_for_the_turns_and_a_pane_takes_it_back() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    // A turn of somebody without a pane, long enough to span the interval and the start of the stop.
    let t = turn(old.port.unwrap(), 2500);
    until("its stop waits for the turn", Duration::from_secs(10), || now(&s, &old).state == State::Draining);
    pane(&s, 1, "late", &old, false);
    until("the stop is taken back", Duration::from_secs(5), || now(&s, &old).state.answers());
    assert!(t.join().unwrap().unwrap().contains("\"finish_reason\":\"stop\""));
    let i = now(&s, &old);
    assert_eq!((i.started_by, &i.owner_change), (StartedBy::Desktop, &None), "an internal withdrawal changes no owner");
    assert!(i.displaced_since.is_some(), "it is still displaced");
    // The pane goes: retired after a turn of its own.
    s.pane_release(1, "late").unwrap();
    let t = turn(old.port.unwrap(), 1500);
    until("it is retired after the turn", Duration::from_secs(15), || now(&s, &old).state == State::Stopped);
    assert!(t.join().unwrap().unwrap().contains("\"finish_reason\":\"stop\""), "the turn ended by itself");
}

/// A person who takes the retirement back keeps the server: it is theirs, and nothing retires it again.
#[test]
fn a_person_who_cancels_a_retirement_keeps_the_server() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    let _t = turn(old.port.unwrap(), 3000);
    until("its stop waits for the turn", Duration::from_secs(10), || now(&s, &old).state == State::Draining);
    let stop = now(&s, &old).operation_id.unwrap();
    s.cancel(&stop).unwrap();
    until("it serves on", Duration::from_secs(5), || now(&s, &old).state.answers());
    let i = now(&s, &old);
    assert_eq!(i.started_by, StartedBy::Cli);
    assert!(i.owner_change.as_ref().is_some_and(|o| o.reason.contains("retirement")), "{i:?}");
    assert!(i.displaced_since.is_none());
    std::thread::sleep(GRACE * 4);
    assert!(now(&s, &old).state.answers());
}

/// A server that stops answering is not taken for idle: its retirement is withdrawn, and it is not stopped by it.
#[test]
fn a_silent_server_is_not_retired_as_idle() {
    let (h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    let port = old.port.unwrap();
    std::thread::spawn(move || {
        let addr = ([127, 0, 0, 1], port).into();
        let _ = dojo_runner::http::request(addr, "GET", "/hang", Duration::from_secs(1));
    });
    set(&s, Role::Primary, "b");
    until("a retirement is withdrawn", Duration::from_secs(20), || events(&h).contains("does not answer its health check"));
    assert!(now(&s, &old).pid.is_some(), "it was not stopped as idle");
}

/// A shutdown that stops the instances is not held up by a mark.
#[test]
fn a_shutdown_is_not_disturbed() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    s.shutdown(true).unwrap();
    until("its process is gone", Duration::from_secs(10), || !alive(old.pid.unwrap()));
}

/// A pane that comes and goes between two looks still starts the interval anew: the server is not retired before a
/// whole interval after it.
#[test]
fn a_pane_between_two_looks_starts_the_interval_anew() {
    let (h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    std::thread::sleep(GRACE * 3 / 4);
    pane(&s, 1, "quick", &old, false);
    s.pane_release(1, "quick").unwrap();
    std::thread::sleep(GRACE * 5 / 8);
    assert!(!events(&h).contains("instance_retiring"), "the interval began again with the pane");
    until("it is retired after a whole interval", Duration::from_secs(10), || now(&s, &old).state == State::Stopped);
}

/// A role that binds the profile again while its retirement waits for a turn withdraws it at once: no owner change,
/// and a cancel that comes after it changes nothing either.
#[test]
fn a_role_binding_withdraws_a_running_retirement_at_once() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    let _t = turn(old.port.unwrap(), 3000);
    until("its stop waits for the turn", Duration::from_secs(10), || now(&s, &old).state == State::Draining);
    let stop = now(&s, &old).operation_id.unwrap();
    set(&s, Role::Helper, "a");
    assert!(now(&s, &old).displaced_since.is_none(), "cleared at once");
    let _ = s.cancel(&stop);
    until("it serves on", Duration::from_secs(5), || now(&s, &old).state.answers());
    let i = now(&s, &old);
    assert_eq!((i.started_by, &i.owner_change), (StartedBy::Desktop, &None), "{i:?}");
}

/// Changing a role can withdraw an automatic stop, but cannot undo a person's explicit stop.
#[test]
fn a_persons_stop_survives_a_role_returning_during_retirement() {
    let (_h, s, _ends) = home();
    window(&s);
    set(&s, Role::Primary, "a");
    let old = app_primary(&s);
    set(&s, Role::Primary, "b");
    let t = turn(old.port.unwrap(), 2500);
    until("the retirement drains", Duration::from_secs(10), || now(&s, &old).state == State::Draining);
    let id = now(&s, &old).operation_id.unwrap();
    let stop = s.stop(Kind::Stop, &old.name, false, None).unwrap();
    assert_eq!(stop.operation_id, id);
    set(&s, Role::Helper, "a");
    let ended = done(&s, &stop);
    assert!(t.join().unwrap().unwrap().contains("\"finish_reason\":\"stop\""));
    assert_eq!(ended.phase, Phase::Done, "{ended:?}");
    assert_eq!(now(&s, &old).state, State::Stopped);
}
