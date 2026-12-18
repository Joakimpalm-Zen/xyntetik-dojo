//! The local override for Primary: read from a file of the test's own home, served by the stand-in Runner. No
//! real home, program or service is used.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::roles::{Harness, Request, Resolve, Role};
use dojo_runner::supervisor::Supervisor;
use serde_json::{Value, json};
use std::path::PathBuf;
use std::sync::Arc;

/// The override file, as the user writes it.
fn local(h: &Home, text: &str) -> PathBuf {
    let path = h.paths.local_folder().join("local");
    std::fs::create_dir_all(h.paths.local_folder()).unwrap();
    std::fs::write(&path, text).unwrap();
    h.made(&path);
    path
}

/// A model file that tells the stand-in Runner how to behave.
fn model(h: &Home, name: &str) -> PathBuf {
    let m = h.dir.path().join(format!("{name}.gguf"));
    std::fs::write(&m, "{}").unwrap();
    h.made(&m);
    m
}

fn set(s: &Arc<Supervisor>, role: Role, profile: Option<&str>, endpoint: Option<&str>) {
    let r = Request::Set { role, profile_id: profile.map(str::to_owned), endpoint_id: endpoint.map(str::to_owned), base_revision: None };
    s.role_request(r).unwrap();
}

fn resolve(s: &Arc<Supervisor>, role: Role) -> Result<Value, ApiError> {
    s.resolve_role(Resolve { base_revision: None, role: Some(role), harness: None }, StartedBy::Cli)
}

/// Wait for the start that an answer of resolve queued.
fn started(s: &Arc<Supervisor>, answer: &Value) -> Instance {
    let op = s.operation(answer["wait"].as_str().expect("a start"), true).unwrap();
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    s.instances().unwrap().into_iter().find(|i| Some(i.instance_id.as_str()) == answer["instance_id"].as_str()).unwrap()
}

/// What the stand-in Runner was given: its environment and its words.
fn given(m: &std::path::Path) -> String {
    std::fs::read_to_string(format!("{}.env", m.display())).unwrap_or_default()
}

const SECRETS: [&str; 3] = ["sk-secretvalue", "tok-secretvalue", "secret.gguf"];

fn holds_no_secret(what: &str, text: &str) {
    for s in SECRETS {
        assert!(!text.contains(s), "{what} holds {s}: {text}");
    }
}

/// Primary serves the override, with its words and its variables, and nothing private of it is shown or kept.
#[test]
fn primary_serves_the_override_and_shows_and_keeps_nothing_private() {
    let h = Home::new();
    h.profile("main", json!({}), json!({}));
    let own = model(&h, "own");
    local(
        &h,
        &format!(
            "# mine\nfile={}\nargs=-c 8192 --api-key sk-secretvalue --kv q8\nenv=OVR_TOKEN=tok-secretvalue RUNNER_X=1\n",
            own.display()
        ),
    );
    let s = h.supervisor();
    set(&s, Role::Primary, Some("main"), None);

    let answer = resolve(&s, Role::Primary).unwrap();
    holds_no_secret("the answer", &answer.to_string());
    assert_eq!(answer["override"]["args"], json!(["-c", "8192", "(private)", "(private)", "--kv", "q8"]), "{answer}");
    assert_eq!(answer["override"]["env_names"], json!(["OVR_TOKEN", "RUNNER_X"]));
    let i = started(&s, &answer);
    assert_eq!((i.name.as_str(), i.profile.as_deref()), ("local", Some("main")), "the role's profile stays beside it");
    assert_eq!(i.local_override.as_ref().unwrap()["file"], json!(own));

    // Runner got all of it.
    let got = given(&own);
    assert!(got.contains("OVR_TOKEN=tok-secretvalue") && got.contains("RUNNER_X=1"), "{got}");
    assert!(got.contains(&format!("-m {} -c 8192 --api-key sk-secretvalue --kv q8", own.display())), "{got}");

    // Nothing private in status, records or events.
    let status = s.status().unwrap();
    assert_eq!(status["local_override"]["state"], "active", "{status}");
    holds_no_secret("status", &status.to_string());
    let roles = s.role_request(Request::List {}).unwrap();
    assert_eq!(roles, status["roles"]);
    assert_eq!(roles["local_override"], json!({"state": "active"}));
    holds_no_secret("the records", &std::fs::read_to_string(h.paths.managed()).unwrap());
    holds_no_secret("the events", &std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default());

    // Asked again, the same instance answers.
    let again = resolve(&s, Role::Primary).unwrap();
    assert_eq!((&again["instance_id"], &again["wait"]), (&json!(i.instance_id), &Value::Null), "{again}");
}

/// A broken override is refused with its reason, which holds nothing of the file, and nothing is served in its
/// place. A profile started without saying it is for Primary is not touched.
#[test]
fn a_broken_override_is_refused_and_nothing_else_is_served() {
    let h = Home::new();
    h.profile("main", json!({}), json!({}));
    local(&h, "file=/no/such/secret.gguf\nenv=A=tok-secretvalue\n");
    let s = h.supervisor();
    set(&s, Role::Primary, Some("main"), None);
    for e in [resolve(&s, Role::Primary).unwrap_err(), s.start_as("p", None, None, Some(Role::Primary), StartedBy::Cli).unwrap_err()] {
        assert_eq!(e.code, Code::OverrideInvalid, "{e:?}");
        assert_eq!(e.details["reason"], json!("file= names a file that is not there"));
        holds_no_secret("the error", &format!("{e:?}"));
    }
    assert!(s.instances().unwrap().is_empty(), "nothing started in its place");
    let status = s.status().unwrap();
    assert_eq!(status["local_override"]["state"], "invalid");
    holds_no_secret("status", &status.to_string());

    let op = done(&s, &s.start("main", Some("main"), None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert!(instance(&s, "main").local_override.is_none());
}

/// A configured Helper, and a profile started without saying it is for Primary, are not touched. The override's
/// instance does not take the name of a profile's instance.
#[test]
fn helper_and_profile_starts_are_untouched_and_names_do_not_meet() {
    let h = Home::new();
    h.profile("main", json!({}), json!({}));
    h.profile("help", json!({}), json!({}));
    let own = model(&h, "own");
    local(&h, &format!("file={}\n", own.display()));
    let s = h.supervisor();
    set(&s, Role::Primary, Some("main"), None);
    set(&s, Role::Helper, Some("help"), None);

    let helper = started(&s, &resolve(&s, Role::Helper).unwrap());
    assert_eq!((helper.profile.as_deref(), &helper.local_override), (Some("help"), &None));
    // A profile instance that is named `local`, started by hand while the override is there.
    let op = done(&s, &s.start("local", Some("main"), None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert!(instance(&s, "local").local_override.is_none(), "a profile start serves the profile");

    let primary = started(&s, &resolve(&s, Role::Primary).unwrap());
    assert_ne!(primary.name, "local");
    assert!(primary.local_override.is_some());
    // The profile instance with Primary's profile is not taken for Primary while the override is there.
    assert_ne!(primary.instance_id, instance(&s, "local").instance_id);
    // A harness whose role is Helper reaches the helper.
    s.role_request(Request::Default { role: Role::Helper, harness: Harness::Deshi, base_revision: None }).unwrap();
    let deshi = s.resolve_role(Resolve { base_revision: None, role: None, harness: Some(Harness::Deshi) }, StartedBy::Cli).unwrap();
    assert_eq!(deshi["instance_id"], json!(helper.instance_id));
}

/// Primary serves the override also when it has no profile, and when it is an attached server, which is neither
/// started, stopped nor changed.
#[test]
fn primary_without_a_profile_or_with_an_attached_server_serves_the_override() {
    let h = Home::new();
    let own = model(&h, "own");
    local(&h, &format!("file={}\n", own.display()));
    let s = h.supervisor();
    let none = started(&s, &resolve(&s, Role::Primary).unwrap());
    assert_eq!((none.profile.as_deref(), none.local_override.is_some()), (None, true));
    done(&s, &s.stop(Kind::Stop, &none.name, true, None).unwrap());

    let e = s.endpoint_add(&format!("http://127.0.0.1:{}", h.limits.ports_managed.end()), Some("hand")).unwrap();
    set(&s, Role::Primary, None, Some(&e.endpoint_id));
    let i = started(&s, &resolve(&s, Role::Primary).unwrap());
    assert!(i.local_override.is_some());
    let after = s.status().unwrap()["endpoints"].clone();
    assert_eq!(after.as_array().unwrap().len(), 1);
    assert_eq!((&after[0]["endpoint_id"], &after[0]["url"]), (&json!(e.endpoint_id), &json!(e.url)));
}

/// A start that says it is for Primary serves the override, or Primary's profile without one. With a profile
/// beside it, or for Helper, it is refused.
#[test]
fn a_start_for_primary_serves_what_primary_serves() {
    let h = Home::new();
    h.profile("main", json!({}), json!({}));
    let s = h.supervisor();
    set(&s, Role::Primary, Some("main"), None);
    let op = done(&s, &s.start_as("p", None, None, Some(Role::Primary), StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert_eq!((instance(&s, "p").profile.as_deref(), instance(&s, "p").local_override.is_none()), (Some("main"), true));
    assert_eq!(s.start_as("q", Some("main"), None, Some(Role::Primary), StartedBy::Cli).unwrap_err().code, Code::InvalidRequest);
    assert_eq!(s.start_as("q", None, None, Some(Role::Helper), StartedBy::Cli).unwrap_err().code, Code::InvalidRequest);

    let own = model(&h, "own");
    local(&h, &format!("file={}\n", own.display()));
    let op = done(&s, &s.start_as("o", None, None, Some(Role::Primary), StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    assert!(instance(&s, "o").local_override.is_some());
    // The override is served once.
    let e = s.start_as("o2", None, None, Some(Role::Primary), StartedBy::Cli).unwrap_err();
    assert!(e.code == Code::Busy && e.message.contains("served as o"), "{e:?}");
}

/// A change of the file is a restart that is needed, and a restart reads it again. Set aside, the override is no
/// longer there: a restart then fails with the reason, and does not serve the profile in its place.
#[test]
fn a_changed_override_needs_a_restart_and_a_restart_reads_it_again() {
    let h = Home::new();
    h.profile("main", json!({}), json!({}));
    let own = model(&h, "own");
    let path = local(&h, &format!("file={}\nargs=-c 4096\n", own.display()));
    let s = h.supervisor();
    set(&s, Role::Primary, Some("main"), None);
    let i = started(&s, &resolve(&s, Role::Primary).unwrap());
    assert!(i.restart_needed.is_empty(), "{:?}", i.restart_needed);

    std::fs::write(&path, format!("file={}\nargs=-c 8192\n", own.display())).unwrap();
    assert!(instance(&s, &i.name).restart_needed.contains(&"local_override".to_string()));
    let op = done(&s, &s.stop(Kind::Restart, &i.name, true, None).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    let now = instance(&s, &i.name);
    assert!(now.restart_needed.is_empty(), "{:?}", now.restart_needed);
    assert_eq!(now.local_override.unwrap()["args"], json!(["-c", "8192"]));
    assert!(given(&own).contains("-c 8192"));

    s.local_toggle(false).unwrap();
    assert!(instance(&s, &i.name).restart_needed.contains(&"local_override".to_string()));
    let op = done(&s, &s.stop(Kind::Restart, &i.name, true, None).unwrap());
    let e = op.error.unwrap();
    assert_eq!((op.phase, e.code), (Phase::Failed, Code::OverrideInvalid), "{}", e.message);
    let after = instance(&s, &i.name);
    assert_eq!((after.state, after.pid), (State::Failed, None), "the profile is not served in its place");
}

/// A paused override instance resumes from the file, read again.
#[test]
fn a_paused_override_resumes_from_the_file() {
    let h = Home::new();
    let own = model(&h, "own");
    local(&h, &format!("file={}\nargs=-c 4096\n", own.display()));
    let s = h.supervisor();
    let i = started(&s, &resolve(&s, Role::Primary).unwrap());
    done(&s, &s.pause(&i.name, true).unwrap());
    assert!(instance(&s, &i.name).pause.is_some());
    let op = done(&s, &s.resume(&i.name, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    let now = instance(&s, &i.name);
    assert!(now.pause.is_none() && now.state.answers(), "{now:?}");
}

/// The toggles rename at the owner's request, refuse when the other name is taken, and never write over a file.
#[test]
fn the_toggles_never_write_over_a_file() {
    let h = Home::new();
    let own = model(&h, "own");
    let path = local(&h, &format!("file={}\nenv=A=tok-secretvalue\n", own.display()));
    let s = h.supervisor();
    assert_eq!(s.local_toggle(false).unwrap()["state"], "saved");
    assert_eq!(s.status().unwrap()["local_override"]["state"], "saved");
    assert_eq!(s.local_toggle(false).unwrap_err().code, Code::NotFound);
    std::fs::write(&path, "the user's new one").unwrap();
    let e = s.local_toggle(true).unwrap_err();
    assert!(e.message.contains("does not write over it"), "{e:?}");
    assert_eq!(std::fs::read_to_string(&path).unwrap(), "the user's new one");
    assert!(std::fs::read_to_string(h.paths.local_folder().join("local.saved")).unwrap().contains("tok-secretvalue"));
    holds_no_secret("the events", &std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default());
}

/// A watch of the roles sees the override's state change: by a toggle through the supervisor, and by hand. It
/// holds the state alone, also without profiles.
#[test]
fn a_role_watch_sees_the_override_turned_off_and_on() {
    use dojo_runner::supervisor::{Told, Topic};
    let h = Home::new();
    let own = model(&h, "own");
    let path = local(&h, &format!("file={}\nenv=A=tok-secretvalue\n", own.display()));
    let s = h.supervisor();
    let (tx, rx) = std::sync::mpsc::channel();
    let watching = s.clone();
    std::thread::spawn(move || {
        let tell = |t: Told| {
            let v = match t {
                Told::First(v) => v["roles"].clone(),
                Told::Changed(Topic::Role, v) => v,
                _ => return true,
            };
            tx.send(v).is_ok()
        };
        let _ = watching.watch(&[Topic::Role], &|| true, &mut { tell });
    });
    let next = || rx.recv_timeout(std::time::Duration::from_secs(5)).expect("a role change");
    let first = next();
    assert_eq!(first["local_override"], json!({"state": "active"}), "{first}");
    s.local_toggle(false).unwrap();
    assert_eq!(next()["local_override"], json!({"state": "saved"}));
    s.local_toggle(true).unwrap();
    assert_eq!(next()["local_override"], json!({"state": "active"}));
    // By hand: broken, then gone. The watch looks at least once a second.
    std::fs::write(&path, "file=relative.gguf\n").unwrap();
    assert_eq!(next()["local_override"], json!({"state": "invalid"}));
    std::fs::remove_file(&path).unwrap();
    let last = next();
    assert_eq!(last["local_override"], json!({"state": "absent"}), "{last}");
    holds_no_secret("the role watch", &last.to_string());
    // Top-level status keeps its whole object.
    assert_eq!(s.status().unwrap()["local_override"]["state"], "absent");
}

/// A model file whose stand-in Runner does as `how` says.
fn model_how(h: &Home, name: &str, how: Value) -> PathBuf {
    let m = h.dir.path().join(format!("{name}.gguf"));
    std::fs::write(&m, how.to_string()).unwrap();
    h.made(&m);
    m
}

/// All that the supervisor kept of an instance's output: every log file of it.
fn kept_output(h: &Home, id: &str) -> String {
    let mut all = String::new();
    for e in std::fs::read_dir(h.paths.logs().join(id)).into_iter().flatten().flatten() {
        all += &std::fs::read_to_string(e.path()).unwrap_or_default();
    }
    all
}

/// Runner may print what it was given. For an override with private values its output is not kept: not in the
/// log, not in a failure's tail. One without private values keeps it.
#[test]
fn runners_output_is_not_kept_when_the_override_holds_private_values() {
    let h = Home::new();
    let says = model_how(&h, "says", json!({"say_all": true}));
    let path = local(&h, &format!("file={}\nargs=--api-key sk-secretvalue\nenv=A=tok-secretvalue\n", says.display()));
    let s = h.supervisor();
    let i = started(&s, &resolve(&s, Role::Primary).unwrap());
    until("the note is in the log", std::time::Duration::from_secs(5), || kept_output(&h, &i.instance_id).contains("not kept"));
    holds_no_secret("the log", &kept_output(&h, &i.instance_id));
    assert!(given(&says).contains("tok-secretvalue"), "Runner itself got it");
    done(&s, &s.stop(Kind::Stop, &i.name, true, None).unwrap());

    // It fails after printing all of it.
    let fails = model_how(&h, "fails", json!({"say_all": true, "fail": "it went wrong"}));
    std::fs::write(&path, format!("file={}\nenv=A=tok-secretvalue\n", fails.display())).unwrap();
    let op = done(&s, &s.start_as(&i.name, None, None, Some(Role::Primary), StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Failed, "{:?}", op.error);
    let failure = instance(&s, &i.name).failure.unwrap();
    let tail = failure.log_tail.join("\n");
    assert!(tail.contains("not kept"), "{tail}");
    holds_no_secret("the failure", &format!("{failure:?}"));
    holds_no_secret("the log", &kept_output(&h, &i.instance_id));
    holds_no_secret("the events", &std::fs::read_to_string(h.paths.logs().join("events.jsonl")).unwrap_or_default());
    done(&s, &s.stop(Kind::Stop, &i.name, true, None).unwrap());

    // Without private values, what Runner says is kept.
    std::fs::write(&path, format!("file={}\nargs=-c 4096\n", says.display())).unwrap();
    let op = done(&s, &s.start_as(&i.name, None, None, Some(Role::Primary), StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done, "{:?}", op.error);
    until("Runner's words are in the log", std::time::Duration::from_secs(5), || kept_output(&h, &i.instance_id).contains("given:"));
}

/// The override and its model file are held against what was read, just before Runner starts: a change while
/// Runner's binary and version are looked at is refused, and nothing starts.
#[test]
fn a_change_while_runner_is_checked_is_refused() {
    for change in ["text", "model"] {
        let h = Home::new();
        let own = model(&h, "own");
        let path = local(&h, &format!("file={}\nargs=-c 4096\n", own.display()));
        let slow = h.paths.versions().join("1.25.1/version_ms");
        std::fs::write(&slow, "1500").unwrap();
        h.made(&slow);
        let s = h.supervisor();
        let asked = h.paths.versions().join("1.25.1/version_asked");
        let _ = std::fs::remove_file(&asked);
        let answer = resolve(&s, Role::Primary).unwrap();
        until("Runner's version is asked", std::time::Duration::from_secs(10), || asked.exists());
        if change == "text" {
            std::fs::write(&path, format!("file={}\nargs=-c 8192\n", own.display())).unwrap();
        } else {
            let other = h.dir.path().join("other.gguf");
            std::fs::write(&other, "{}").unwrap();
            std::fs::rename(&other, &own).unwrap();
        }
        let op = s.operation(answer["wait"].as_str().unwrap(), true).unwrap();
        let e = op.error.unwrap_or_else(|| panic!("{change}: started"));
        assert_eq!((op.phase, e.code), (Phase::Failed, Code::OverrideInvalid), "{change}: {}", e.message);
        assert!(e.message.contains("changed while Runner was being checked"), "{change}: {}", e.message);
        assert!(given(&own).is_empty(), "{change}: Runner did not start");
    }
}
