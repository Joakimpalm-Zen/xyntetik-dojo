//! The built program as its users meet it: the command line, the socket, and a supervisor that is killed.
//! These use the real port range, so they run one at a time.
mod common;
use common::*;
use dojo_runner::client::Client;
use dojo_runner::contract::*;
use dojo_runner::server;
use dojo_runner::setup::Paths;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::process::{Command, Output};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

const S5: Duration = Duration::from_secs(5);

/// A home whose supervisor is a process of its own, ended with the test.
struct Desk {
    h: Home,
    _one: MutexGuard<'static, ()>,
}

impl Desk {
    fn new(h: Home) -> Self {
        static ONE: Mutex<()> = Mutex::new(());
        let _one = ONE.lock().unwrap_or_else(|e| e.into_inner());
        std::fs::write(h.dir.path().join(".profile"), "echo Welcome back\nexport HF_TOKEN=token-of-the-test\nexport SECRET=x\n").unwrap();
        h.made(&h.dir.path().join(".profile"));
        Self { h, _one }
    }
    fn command(&self, args: &[&str]) -> Command {
        let mut c = guard::command(self.h.dir.path(), DOJO_RUNNER);
        c.args(args).env("RUNNER_GPU_FALLBACK", "fail");
        c
    }
    fn run(&self, args: &[&str]) -> Output {
        self.command(args).output().unwrap()
    }
    /// The exit code, and the result or the error.
    fn json(&self, args: &[&str]) -> (i32, Value) {
        let mut all = args.to_vec();
        all.push("--json");
        let o = self.run(&all);
        let v: Value = serde_json::from_slice(&o.stdout).unwrap_or_else(|e| panic!("{args:?}: {e}: {o:?}"));
        assert_eq!((&v["schema"], &v["id"]), (&json!(SCHEMA), &Value::Null));
        let key = if v["ok"] == json!(true) { "result" } else { "error" };
        (o.status.code().unwrap(), v[key].clone())
    }
    fn instance(&self, name: &str) -> Value {
        let (_, v) = self.json(&["list"]);
        v["instances"].as_array().unwrap().iter().find(|i| i["name"] == json!(name)).unwrap().clone()
    }
    fn supervisor_pid(&self) -> u32 {
        self.json(&["status"]).1["supervisor"]["pid"].as_u64().unwrap() as u32
    }
    fn signal(&self, pid: u32, s: nix::sys::signal::Signal) {
        nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), s).unwrap();
    }
}

impl Drop for Desk {
    fn drop(&mut self) {
        let (home, paths) = (self.h.dir.path(), &self.h.paths);
        if !guard::is_used(home) {
            return;
        }
        // Nothing here panics before all of it is done.
        let read = |p: &Path| std::fs::read(p).ok().and_then(|t| serde_json::from_slice::<Value>(&t).ok()).unwrap_or_default();
        let of = |v: &Value| v["pid"].as_u64().and_then(|p| i32::try_from(p).ok()).filter(|p| *p > 1);
        let runners: Vec<i32> = read(&paths.managed())["instances"].as_array().into_iter().flatten().filter_map(of).collect();
        let asked = guard::try_command_in(home, &guard::run_folder(home), DOJO_RUNNER);
        let asked = asked.and_then(|mut c| c.args(["shutdown", "--stop-instances"]).output().map_err(|e| e.to_string()));
        let gone = |is: &dyn Fn() -> bool| {
            let end = std::time::Instant::now() + S5;
            while is() && std::time::Instant::now() < end {
                std::thread::sleep(Duration::from_millis(10));
            }
            !is()
        };
        let mut left = vec![];
        if !gone(&|| server::is_taken(paths)) {
            // The lock says who has it.
            let pid = of(&read(&paths.lock()));
            left.push(format!("its supervisor {pid:?}, which was asked to end: {}", asked.is_ok_and(|o| o.status.success())));
            if let Some(pid) = pid {
                let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), nix::sys::signal::SIGKILL);
            }
        }
        // They end with it, or with its end. That closes their ports, whichever those were.
        for pid in runners {
            if !gone(&|| alive(pid as u32)) {
                left.push(format!("the Runner {pid}"));
                let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid), nix::sys::signal::SIGKILL);
            }
        }
        if !left.is_empty() {
            let m = format!("after the test there was still {left:?}");
            if std::thread::panicking() { eprintln!("{m}") } else { panic!("{m}") }
        }
    }
}

fn pid_of(v: &Value) -> u32 {
    v["pid"].as_u64().unwrap_or_else(|| panic!("no pid: {v}")) as u32
}

#[test]
fn twenty_clients_at_once_get_one_supervisor() {
    let b = Desk::new(Home::new());
    let all: Vec<_> = (0..20).map(|_| b.command(&["status", "--json"]).stdout(std::process::Stdio::piped()).spawn().unwrap()).collect();
    let mut pids: Vec<u64> = all
        .into_iter()
        .map(|c| {
            let o = c.wait_with_output().unwrap();
            let v: Value = serde_json::from_slice(&o.stdout).unwrap();
            v["result"]["supervisor"]["pid"].as_u64().unwrap()
        })
        .collect();
    pids.dedup();
    assert_eq!(pids.len(), 1, "{pids:?}");
    let mode = |p: &Path| std::fs::metadata(p).unwrap().permissions().mode() & 0o777;
    assert_eq!((mode(&b.h.paths.run), mode(&b.h.paths.socket())), (0o700, 0o600));
    let (code, v) = b.json(&["ensure"]);
    assert_eq!((code, v["socket"].as_str()), (0, b.h.paths.socket().to_str()));
    // After a shutdown the next client gets a new one, with the old socket's name free.
    assert_eq!(b.json(&["shutdown"]).0, 0);
    assert_ne!(u64::from(b.supervisor_pid()), pids[0]);
}

/// Nineteen of the twenty started one in vain, and it waits a moment for the lock. The shutdown frees the lock.
#[test]
fn after_a_shutdown_no_supervisor_comes_up_that_lost_the_race_before() {
    let b = Desk::new(Home::new());
    let all: Vec<_> = (0..20).map(|_| b.command(&["status"]).stdout(std::process::Stdio::null()).spawn().unwrap()).collect();
    for mut c in all {
        assert!(c.wait().unwrap().success());
    }
    assert_eq!(b.json(&["shutdown"]).0, 0);
    // Longer than such a one waits. Once there, it would stay for ten minutes.
    std::thread::sleep(Duration::from_millis(1500));
    assert!(!server::is_taken(&b.h.paths), "nobody asked for this one");
}

#[test]
fn the_command_line_starts_a_runner_that_outlives_it() {
    let b = Desk::new(Home::new());
    let model = b.h.profile("a", json!({"load_ms": 200}), json!({}));
    let (code, op) = b.json(&["start", "a", "--profile", "a"]);
    assert_eq!((code, &op["phase"], &op["kind"]), (0, &json!("done"), &json!("start")));
    let i = b.instance("a");
    assert_eq!((&i["state"], &i["started_by"]), (&json!("serving"), &json!("cli")));
    let port = i["port"].as_u64().unwrap();
    assert!((18200..=18299).contains(&port));

    // It got the login shell's environment, cut to the list. No value of it is in any file of ours.
    let env = std::fs::read_to_string(format!("{}.env", model.display())).unwrap();
    assert!(env.contains("HF_TOKEN=token-of-the-test"), "{env}");
    assert!(env.contains("(SIGTERM blocked: false)"), "a Runner with SIGTERM blocked cannot be asked to stop");
    assert!(!env.contains("SECRET") && !env.contains("RUNNER_GPU_FALLBACK"), "{env}");
    let managed = std::fs::read_to_string(b.h.paths.managed()).unwrap();
    assert!(managed.contains("\"HF_TOKEN\""));
    for f in walk(&b.h.dir.path().join(".dojo")) {
        assert!(!String::from_utf8_lossy(&std::fs::read(&f).unwrap()).contains("token-of-the-test"), "{}", f.display());
    }

    let text = String::from_utf8(b.run(&["list"]).stdout).unwrap();
    assert!(text.contains("SERVING") && text.contains("fake.gguf"), "{text}");
    let (code, e) = b.json(&["shutdown"]);
    assert_eq!((code, &e["code"]), (1, &json!("busy")));
    let (code, op) = b.json(&["stop", "a"]);
    assert_eq!((code, &op["ended_by"]), (0, &json!("itself")));
    assert!(!alive(pid_of(&i)));
    let logs = b.h.paths.logs().join(i["instance_id"].as_str().unwrap());
    assert!(logs.is_dir());
    assert_eq!(b.run(&["remove", "a"]).status.code(), Some(0));
    assert_eq!((b.json(&["list"]).1, logs.exists()), (json!({"instances": []}), false));
}

fn walk(d: &Path) -> Vec<std::path::PathBuf> {
    let mut all = vec![];
    for e in std::fs::read_dir(d).unwrap().flatten() {
        let t = e.file_type().unwrap();
        if t.is_dir() {
            all.extend(walk(&e.path()));
        } else if t.is_file() {
            all.push(e.path());
        }
    }
    all
}

#[test]
fn exit_codes_and_refusals() {
    let b = Desk::new(Home::new());
    b.h.profile("bad", json!({"fail": "error: no such tensor"}), json!({}));
    for usage in [&["dance"][..], &["start"], &["stop", "a", "--profile", "x"], &["start", "a", "--port", "many"], &["list", "--what"]] {
        assert_eq!(b.run(usage).status.code(), Some(2), "{usage:?}");
    }
    let (code, e) = b.json(&["stop", "nobody"]);
    assert_eq!((code, &e["code"]), (1, &json!("not_found")));
    let (code, e) = b.json(&["start", "bad", "--profile", "bad"]);
    assert_eq!((code, &e["code"], &e["message"]), (1, &json!("exited_at_start"), &json!("error: no such tensor")));
    assert_eq!(e["details"]["operation"]["phase"], json!("failed"));
    // A folder too deep for a socket is said, and not met as an odd error later.
    let deep = b.h.dir.path().join("d".repeat(90));
    let o = guard::command_in(b.h.dir.path(), &deep, DOJO_RUNNER).args(["status", "--json"]).output().unwrap();
    assert_eq!(o.status.code(), Some(3));
    assert!(String::from_utf8_lossy(&o.stdout).contains("DOJO_RUNNER_RUN_DIR"));
}

#[test]
fn a_killed_supervisor_takes_its_runners_along_and_the_next_one_says_so() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    b.json(&["start", "a", "--profile", "a"]);
    let runner = pid_of(&b.instance("a"));
    b.signal(b.supervisor_pid(), nix::sys::signal::SIGKILL);
    until("the Runner is gone", Duration::from_secs(3), || !alive(runner));
    let i = b.instance("a");
    assert_eq!((&i["state"], &i["pid"], &i["failure"]["code"]), (&json!("stopped"), &Value::Null, &json!("supervisor_ended")));
    // Nothing starts by itself. Asked to, it starts with what it had.
    assert_eq!(b.json(&["start", "a"]).0, 0);
    assert_eq!(b.instance("a")["failure"], Value::Null);
}

#[test]
fn a_supervisor_asked_to_end_stops_its_runners_first() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    b.json(&["start", "a", "--profile", "a"]);
    let (runner, sup) = (pid_of(&b.instance("a")), b.supervisor_pid());
    b.signal(sup, nix::sys::signal::SIGTERM);
    until("both are gone", S5, || !alive(runner) && !alive(sup));
    let i = b.instance("a");
    assert_eq!((&i["state"], &i["failure"]), (&json!("stopped"), &Value::Null), "a stop, and no loss");
}

#[test]
fn a_runner_that_survived_its_supervisor_is_listed_and_can_be_stopped() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({"ignore_parent": true}), json!({}));
    b.json(&["start", "a", "--profile", "a"]);
    let runner = pid_of(&b.instance("a"));
    b.signal(b.supervisor_pid(), nix::sys::signal::SIGKILL);
    let i = b.instance("a");
    assert_eq!((&i["state"], &i["failure"]["code"], pid_of(&i)), (&json!("failed"), &json!("orphan"), runner));
    assert_eq!(b.json(&["start", "a"]).1["code"], json!("busy"));
    assert_eq!(b.json(&["restart", "a"]).1["code"], json!("orphan"));
    assert!(alive(runner));
    let (code, op) = b.json(&["stop", "a"]);
    assert_eq!((code, &op["ended_by"]), (0, &json!("itself")));
    assert!(!alive(runner));
    assert_eq!(b.instance("a")["state"], json!("stopped"));
}

/// The first supervisor must really be gone. Two in-process supervisors bypass the
/// records lock and race to replace managed.json when the old child exits.
#[test]
fn the_next_supervisor_can_pause_an_orphan_and_resume_on_the_same_port() {
    let b = Desk::new(Home::new());
    b.h.profile("orp", json!({"ignore_parent": true}), json!({}));
    assert_eq!(b.json(&["start", "orp", "--profile", "orp"]).0, 0);
    let initial = b.instance("orp");
    let (runner, port) = (pid_of(&initial), initial["port"].as_u64().unwrap());
    let first = b.supervisor_pid();
    b.signal(first, nix::sys::signal::Signal::SIGKILL);
    until("the first supervisor is gone", S5, || !alive(first));
    let orphan = b.instance("orp");
    assert_ne!(b.supervisor_pid(), first);
    assert_eq!(orphan["failure"]["code"], "orphan");
    assert_eq!(pid_of(&orphan), runner);
    assert!(alive(runner));
    let (code, pause) = b.json(&["pause", "orp"]);
    assert_eq!((code, pause["phase"].as_str()), (0, Some("done")), "{:?}", pause["code"]);
    assert!(!alive(runner));
    let paused = b.instance("orp");
    assert_eq!(paused["state"], "stopped");
    assert_eq!(paused["pause"]["port"], port);
    let (code, resume) = b.json(&["resume", "orp"]);
    assert_eq!((code, resume["phase"].as_str()), (0, Some("done")), "{:?}", resume["code"]);
    let resumed = b.instance("orp");
    assert_eq!(resumed["state"], "serving");
    assert_eq!(resumed["port"], port);
    assert_eq!(resumed["pause"], Value::Null);
    assert_ne!(pid_of(&resumed), runner);
    assert!(alive(pid_of(&resumed)));
}

#[test]
fn a_recorded_pid_that_is_another_process_now_is_left_alone() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    b.json(&["start", "a", "--profile", "a"]);
    b.signal(b.supervisor_pid(), nix::sys::signal::SIGKILL);
    let mut records: Value = serde_json::from_slice(&std::fs::read(b.h.paths.managed()).unwrap()).unwrap();
    // One that began in the same moment as the Runner, as far as the system counts moments, has the start that
    // was recorded. Then it is the Runner with another program for all that can be seen, and it is kept. So this
    // takes one that began later: within a hundredth of a second on Linux, and within a second on a Mac.
    let recorded = records["instances"][0]["process_start"].as_str().expect("the start of the Runner was recorded").to_string();
    let until = Instant::now() + S5;
    let mut other = loop {
        let one = Theirs(guard::tool("sleep").arg("60").spawn().unwrap());
        match dojo_runner::process::start_time(one.pid()) {
            Some(start) if start != recorded => break one,
            // The same start, or none that can be found out. Not for long.
            _ => assert!(Instant::now() < until, "no process has a start that is known and is not the Runner's"),
        }
        std::thread::sleep(Duration::from_millis(20));
    };
    records["instances"][0]["pid"] = json!(other.pid());
    std::fs::write(b.h.paths.managed(), records.to_string()).unwrap();
    assert_eq!(b.instance("a")["state"], json!("stopped"));
    b.json(&["stop", "a", "--now"]);
    b.json(&["shutdown", "--stop-instances"]);
    assert!(other.lives());
}

#[test]
fn a_record_that_cannot_be_read_is_put_aside() {
    let b = Desk::new(Home::new());
    std::fs::write(b.h.paths.managed(), "{\"schema\":").unwrap();
    b.h.made(&b.h.paths.managed());
    assert_eq!(b.json(&["list"]).1, json!({"instances": []}));
    assert_eq!(std::fs::read_to_string(b.h.paths.managed().with_extension("unreadable")).unwrap(), "{\"schema\":");
}

#[test]
fn the_socket_keeps_the_envelope_and_answers_out_of_turn() {
    let b = Desk::new(Home::new());
    b.h.profile("slow", json!({"load_ms": 1500}), json!({}));
    b.json(&["ensure"]);
    let mut s = UnixStream::connect(b.h.paths.socket()).unwrap();
    let mut r = BufReader::new(s.try_clone().unwrap());
    let mut read = || {
        let mut t = String::new();
        r.read_line(&mut t).unwrap();
        serde_json::from_str::<Value>(&t).unwrap()
    };
    let mut say = |t: &str| s.write_all(format!("{t}\n").as_bytes()).unwrap();
    for (line, code) in [
        ("hello", "invalid_request"),
        (r#"{"schema":"dojo.runner.v9","id":"1","op":"status"}"#, "protocol_mismatch"),
        (r#"{"schema":"dojo.runner.v1","id":"1","op":"instance.dance"}"#, "invalid_request"),
        (r#"{"schema":"dojo.runner.v1","id":"1","op":"status","params":{"hots":"x"}}"#, "invalid_request"),
        (
            r#"{"schema":"dojo.runner.v1","id":"1","op":"instance.start","params":{"name":"slow","profile":"slow","host":"other"}}"#,
            "invalid_request",
        ),
        (r#"{"schema":"dojo.runner.v1","id":"1","op":"desktop.quit"}"#, "invalid_request"),
    ] {
        say(line);
        let a = read();
        assert_eq!((&a["ok"], &a["error"]["code"]), (&json!(false), &json!(code)), "{line}");
    }
    // The app's connection: its start is the desktop's, and a long wait holds up no other answer.
    say(r#"{"schema":"dojo.runner.v1","id":"h","op":"desktop.hello"}"#);
    assert_eq!(read()["id"], json!("h"));
    say(r#"{"schema":"dojo.runner.v1","id":"s","op":"instance.start","params":{"name":"slow","profile":"slow"}}"#);
    let op = read()["result"]["operation_id"].as_str().unwrap().to_string();
    say(&format!(r#"{{"schema":"dojo.runner.v1","id":"w","op":"operation.get","params":{{"operation_id":"{op}","wait":true}}}}"#));
    say(r#"{"schema":"dojo.runner.v1","id":"l","op":"instance.list"}"#);
    let a = read();
    assert_eq!((&a["id"], &a["result"]["instances"][0]["started_by"]), (&json!("l"), &json!("desktop")));
    let a = read();
    assert_eq!((&a["id"], &a["result"]["phase"]), (&json!("w"), &json!("done")));
    let runner = pid_of(&b.instance("slow"));
    say(r#"{"schema":"dojo.runner.v1","id":"q","op":"desktop.quit"}"#);
    assert_eq!(read()["result"]["operations"][0]["kind"], json!("stop"));
    until("it ends with the app", S5, || !alive(runner));
}

#[test]
fn an_attached_server_is_remembered_and_never_stopped() {
    let b = Desk::new(Home::new());
    let model = b.h.profile("t", json!({}), json!({}));
    let mut theirs = Theirs::start(18390, &model);
    until("theirs serves", S5, || std::net::TcpStream::connect(("127.0.0.1", 18390)).is_ok());
    let (code, e) = b.json(&["endpoint", "add", "http://localhost:18390", "--name", "hand"]);
    assert_eq!((code, &e["reachable"], &e["url"]), (0, &json!(true), &json!("http://127.0.0.1:18390")));
    for op in ["stop", "restart"] {
        assert_eq!(b.json(&[op, "hand", "--now"]).1["code"], json!("not_managed"));
    }
    assert_eq!(b.json(&["shutdown", "--stop-instances"]).0, 0);
    assert!(theirs.lives());
    let seen = || b.json(&["status"]).1["endpoints"][0].clone();
    until("the next supervisor sees it", S5, || seen()["reachable"] == json!(true));
    drop(theirs);
    until("it is seen to be gone", Duration::from_secs(10), || seen()["reachable"] == json!(false));
    assert_eq!(seen()["resident_model"], json!("fake.gguf"), "the last that was known");
    assert_eq!(b.json(&["endpoint", "remove", "hand"]).0, 0);
    assert_eq!(b.json(&["status"]).1["endpoints"], json!([]));
}

/// The lines of a program that runs on, as they come.
fn lines_of(b: &Desk, args: &[&str]) -> (Theirs, std::sync::mpsc::Receiver<String>) {
    let mut c = b.command(args).stdout(std::process::Stdio::piped()).spawn().unwrap();
    let out = BufReader::new(c.stdout.take().unwrap());
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || out.lines().map_while(Result::ok).take_while(|l| tx.send(l.clone()).is_ok()).count());
    (Theirs(c), rx)
}

#[test]
fn a_log_is_read_and_followed_from_one_run_to_the_next() {
    let b = Desk::new(Home::new());
    let model = b.h.profile("a", json!({}), json!({}));
    b.json(&["start", "a", "--profile", "a"]);
    let first = format!("loading {}", model.display());
    let (code, l) = b.json(&["logs", "a"]);
    assert_eq!((code, &l["lines"][0], &l["more"], l["lines"].as_array().unwrap().len()), (0, &json!(first), &json!(false), 2), "{l}");
    let run = l["run"].as_str().unwrap().to_string();
    let last = String::from_utf8(b.run(&["logs", "a", "--lines", "1"]).stdout).unwrap();
    assert!(last.starts_with("server listening on ") && last.lines().count() == 1, "{last}");
    assert_eq!(b.json(&["logs", "nobody"]).1["code"], json!("not_found"));

    let (mut c, rx) = lines_of(&b, &["logs", "a", "--follow", "--json"]);
    let next = || serde_json::from_str::<Value>(&rx.recv_timeout(S5).unwrap()).unwrap();
    assert_eq!(next()["result"]["lines"], l["lines"]);
    b.json(&["restart", "a"]);
    let (mut all, mut runs, mut seq) = (vec![], vec![], 0);
    while !all.last().is_some_and(|l: &String| l.starts_with("server listening")) {
        let e = next();
        seq += 1;
        assert_eq!((&e["schema"], &e["event"], &e["seq"], &e["id"]), (&json!(SCHEMA), &json!("log"), &json!(seq), &Value::Null));
        runs.push(e["data"]["run"].as_str().unwrap().to_string());
        all.extend(e["data"]["lines"].as_array().unwrap().iter().map(|l| l.as_str().unwrap().to_string()));
    }
    assert_eq!((all[0].as_str(), &all[1]), ("server: shutting down", &first), "{all:?}");
    assert!(runs[0] == run && *runs.last().unwrap() != run, "a client sees where the next run begins");
    b.json(&["stop", "a"]);
    b.json(&["remove", "a"]);
    until("it ends, as there is nothing left to follow", S5, || rx.recv_timeout(S5).is_err() || !c.lives());
    // A reader that goes away is no fault.
    let o = guard::tool("sh").args(["-c", &format!("'{DOJO_RUNNER}' --help | head -1")]).output().unwrap();
    assert!(o.stderr.is_empty(), "{}", String::from_utf8_lossy(&o.stderr));
}

#[test]
fn a_watch_and_a_cancel_from_the_command_line() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({"load_ms": 600_000}), json!({}));
    b.json(&["ensure"]);
    let (_c, rx) = lines_of(&b, &["watch", "--json"]);
    let next = || serde_json::from_str::<Value>(&rx.recv_timeout(S5).unwrap()).unwrap();
    assert_eq!(next()["result"]["instances"], json!([]));
    let (_, op) = b.json(&["start", "a", "--profile", "a", "--no-wait"]);
    let id = op["operation_id"].as_str().unwrap();
    let see = |object: &str, field: &str, value: &str| loop {
        let e = next();
        if e["event"] == json!(object) && e["data"][field] == json!(value) {
            return;
        }
    };
    see("instance", "state", "starting");
    assert_eq!(b.json(&["cancel", id]).0, 0);
    see("operation", "phase", "cancelled");
    assert_eq!(b.json(&["op", id, "--wait"]).1["phase"], json!("cancelled"));
    assert_eq!(b.instance("a")["state"], json!("stopped"));
}

/// Against the real release page, with DOJO_TEST_MODEL. It fetches 36 MB twice.
#[test]
#[ignore = "SKIPPED unless asked for: it uses the network, and needs DOJO_TEST_MODEL"]
fn real_releases_are_installed_and_the_oldest_that_works_does() {
    let model = needs("DOJO_TEST_MODEL");
    let h = Home::new();
    std::fs::remove_dir_all(h.paths.versions()).unwrap();
    let b = Desk::new(h);
    let (code, v) = b.json(&["version", "check"]);
    eprintln!("newest: {v}");
    assert_eq!((code, &v["installed"]), (0, &json!(false)));
    for version in ["1.25.0", "1.25.1"] {
        let t = Instant::now();
        let (code, op) = b.json(&["version", "install", version]);
        assert_eq!(code, 0, "{op}");
        eprintln!("{version}: {} bytes in {:?}", op["progress"]["done_bytes"], t.elapsed());
    }
    eprint!("{}", String::from_utf8(b.run(&["version", "list"]).stdout).unwrap());
    b.h.profile_for("real", Path::new(&model), json!({"context": {"mode": "fixed", "tokens": 4096}, "gpu": {"mode": "off"}}));
    assert_eq!(b.json(&["version", "select", "1.25.0"]).0, 0);
    let (code, op) = b.json(&["start", "real", "--profile", "real"]);
    assert_eq!(code, 0, "{op}");
    let i = b.instance("real");
    assert_eq!((&i["runner_version"], &i["state"], &i["context"]), (&json!("1.25.0"), &json!("serving"), &json!(4096)));
    assert_eq!(i["binary_checks"], json!(["release_sums", "built_in_digest"]));
    b.json(&["version", "select", "newest"]);
    assert_eq!(b.instance("real")["restart_needed"], json!(["version"]));
    let (code, op) = b.json(&["restart", "real"]);
    assert_eq!((code, &op["ended_by"]), (0, &json!("itself")), "{op}");
    assert_eq!(b.instance("real")["runner_version"], json!("1.25.1"));
    assert_eq!(b.json(&["stop", "real"]).1["ended_by"], json!("itself"));
}

/// The contract against the real program:
/// DOJO_TEST_RUNNER=/path/runner DOJO_TEST_MODEL=/path/model.gguf cargo test -- --include-ignored
#[test]
#[ignore = "SKIPPED unless asked for: it needs DOJO_TEST_RUNNER and DOJO_TEST_MODEL"]
fn a_real_runner_starts_serves_unloads_restarts_and_stops() {
    let (runner, model) = (needs("DOJO_TEST_RUNNER"), needs("DOJO_TEST_MODEL"));
    let b = Desk::new(Home::with_runner(Path::new(&runner)));
    let cpu = json!({"context": {"mode": "fixed", "tokens": 4096}, "gpu": {"mode": "off"}});
    b.h.profile_for("real", Path::new(&model), cpu);
    let t = Instant::now();
    let (code, op) = b.json(&["start", "real", "--profile", "real"]);
    assert_eq!(code, 0, "{op}");
    eprintln!("served after {:?}", t.elapsed());
    let i = b.instance("real");
    eprintln!("{}", serde_json::to_string_pretty(&i).unwrap());
    assert_eq!((&i["state"], &i["context"], &i["slots"], &i["active_requests"]), (&json!("serving"), &json!(4096), &json!(1), &json!(0)));
    let name = Path::new(&model).file_name().unwrap().to_str().unwrap();
    assert_eq!(i["resident_model"], json!(name));
    let (pid, port) = (pid_of(&i), i["port"].as_u64().unwrap() as u16);

    // One real turn, in the middle of which a stop for a restart has to wait.
    let turn = std::thread::spawn(move || completion(port, 60));
    until("the turn runs", Duration::from_secs(20), || !get(port, "/health").contains("\"active_requests\":0"));
    let (code, op) = b.json(&["restart", "real"]);
    assert_eq!((code, &op["ended_by"]), (0, &json!("itself")), "{op}");
    let reply: Value = serde_json::from_str(&turn.join().unwrap()).unwrap();
    eprintln!("turn: {} tokens, finish_reason {}", reply["usage"]["completion_tokens"], reply["choices"][0]["finish_reason"]);
    assert_eq!(reply["usage"]["completion_tokens"], json!(60), "the drain let the turn finish: {reply}");
    let again = b.instance("real");
    assert_eq!(again["port"], i["port"]);
    assert_ne!(pid_of(&again), pid);

    let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
    s.write_all(b"POST /unload HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n").unwrap();
    until("unloaded", S5, || b.instance("real")["state"] == json!("unloaded"));
    let (code, op) = b.json(&["stop", "real"]);
    assert_eq!((code, &op["ended_by"]), (0, &json!("itself")));
    assert!(!alive(pid_of(&again)));

    // A supervisor that is killed takes the real one along too.
    b.json(&["start", "real"]);
    let pid = pid_of(&b.instance("real"));
    b.signal(b.supervisor_pid(), nix::sys::signal::SIGKILL);
    let t = Instant::now();
    until("the real Runner is gone", Duration::from_secs(3), || !alive(pid));
    eprintln!("gone {:?} after its supervisor", t.elapsed());

    // The app quits while a turn runs. A quit waits for nothing, and Runner gives the turn two seconds.
    b.supervisor_pid();
    let mut app = Client::open(&b.h.paths).unwrap();
    app.ask("desktop.hello", json!({})).unwrap().unwrap();
    let o = app.ask("instance.start", json!({"name": "app", "profile": "real"})).unwrap().unwrap();
    app.ask("operation.get", json!({"operation_id": o["operation_id"], "wait": true})).unwrap().unwrap();
    let port = b.instance("app")["port"].as_u64().unwrap() as u16;
    let turn = std::thread::spawn(move || completion(port, 3000));
    until("the turn runs", Duration::from_secs(20), || !get(port, "/health").contains("\"active_requests\":0"));
    let t = Instant::now();
    app.ask("desktop.quit", json!({})).unwrap().unwrap();
    let reply: Value = serde_json::from_str(&turn.join().unwrap()).unwrap();
    let (tokens, why) = (&reply["usage"]["completion_tokens"], &reply["choices"][0]["finish_reason"]);
    eprintln!("a quit during a turn: answered after {:?} with {tokens} of 3000 tokens, finish_reason {why}", t.elapsed());
    assert!(tokens.as_u64().unwrap() < 3000 && t.elapsed() < Duration::from_secs(10), "{reply}");
    until("it has ended", Duration::from_secs(12), || b.instance("app")["state"] == json!("stopped"));

    // With two slots, and with a file that is no model.
    let two = json!({"context": {"mode": "fixed", "tokens": 4096}, "gpu": {"mode": "off"}, "slots": 2});
    b.h.profile_for("two", Path::new(&model), two);
    assert_eq!(b.json(&["start", "two", "--profile", "two"]).0, 0);
    let i = b.instance("two");
    assert_eq!((&i["state"], &i["slots"], &i["resident_model"]), (&json!("serving"), &json!(2), &json!(name)));
    let bad = b.h.dir.path().join("bad.gguf");
    std::fs::write(&bad, [7u8; 100]).unwrap();
    b.h.profile_for("bad", &bad, json!({}));
    let (code, e) = b.json(&["start", "bad", "--profile", "bad"]);
    eprintln!("refused: {}", e["message"]);
    assert_eq!((code, &e["code"]), (1, &json!("exited_at_start")));
}

fn completion(port: u16, tokens: u32) -> String {
    use std::io::Read;
    let body = format!(r#"{{"prompt":"Count from one to fifty in words:","max_tokens":{tokens},"temperature":0,"ignore_eos":true}}"#);
    let mut s = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
    write!(s, "POST /v1/completions HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
    let mut all = String::new();
    s.read_to_string(&mut all).unwrap();
    all.split_once("\r\n\r\n").unwrap().1.to_string()
}

/// One home has one set of records, so it has one supervisor, wherever the sockets are. A second one would take
/// the first one's live servers for orphans.
#[test]
fn another_run_folder_does_not_make_another_supervisor() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    assert_eq!(b.json(&["start", "a", "--profile", "a"]).0, 0);
    let before = b.instance("a");
    let elsewhere = b.h.dir.path().join(".dojo/run2");
    let ask = |args: &[&str]| guard::command_in(b.h.dir.path(), &elsewhere, DOJO_RUNNER).args(args).arg("--json").output().unwrap();
    let began = Instant::now();
    let (seen, ended) = (ask(&["status"]), ask(&["shutdown", "--stop-instances"]));
    let took = began.elapsed();
    let after = b.instance("a");
    for o in [seen, ended] {
        let v: Value = serde_json::from_slice(&o.stdout).unwrap();
        let m = v["error"]["message"].as_str().unwrap_or_else(|| panic!("it worked: {v}")).to_string();
        assert!(m.contains(b.h.paths.run.to_str().unwrap()) && m.contains(&b.supervisor_pid().to_string()), "{m}");
    }
    assert!(took < Duration::from_secs(10), "{took:?}");
    assert_eq!((&after["pid"], &after["state"], &after["failure"]), (&before["pid"], &json!("serving"), &Value::Null));
    // With the first one gone, the other folder is as good as any.
    assert_eq!(b.json(&["shutdown", "--stop-instances"]).0, 0);
    let (o, ended) = (ask(&["list"]), ask(&["shutdown", "--stop-instances"]));
    assert!(o.status.success() && ended.status.success(), "{o:?} {ended:?}");
    assert_eq!(serde_json::from_slice::<Value>(&o.stdout).unwrap()["result"]["instances"][0]["name"], json!("a"));
}

/// The other way round: a socket that two homes share. Its supervisor has the records of one of them.
#[test]
fn a_client_does_not_use_the_supervisor_of_another_home() {
    let b = Desk::new(Home::new());
    let pid = b.supervisor_pid();
    let other = Paths { runner: b.h.dir.path().join("other/runner"), run: b.h.paths.run.clone() };
    let e = Client::ensure(&other, Path::new("/no/such")).err().expect("it is another home's");
    assert!(e.contains(b.h.paths.runner.to_str().unwrap()) && e.contains(&pid.to_string()), "{e}");
}

/// Several look for a supervisor at once, and each starts one. All but one of those end at once. Whoever started
/// such a one may go on for days, and does not keep it as a zombie.
#[test]
fn a_supervisor_that_was_one_too_many_is_collected() {
    let b = Desk::new(Home::new());
    let piped = std::process::Stdio::piped;
    let mut all: Vec<_> = (0..8).map(|_| b.command(&["watch", "--json"]).stdout(piped()).spawn().unwrap()).collect();
    for watch in &mut all {
        let mut line = String::new();
        BufReader::new(watch.stdout.as_mut().unwrap()).read_line(&mut line).unwrap();
        assert!(line.contains("protocol"), "{line}");
    }
    let children = || all.iter().map(|c| common::children(&c.id().to_string()).len()).sum::<usize>();
    let end = Instant::now() + S5;
    while children() > 1 && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(50));
    }
    let left = children();
    for mut watch in all {
        let _ = watch.kill();
        let _ = watch.wait();
    }
    assert!(left <= 1, "{left}: only the supervisor that stayed");
}

/// Somebody keeps the records and the socket in one folder. Those are two locks all the same.
#[test]
fn one_folder_for_records_and_socket_is_one_supervisors() {
    let h = Home::new();
    let both = h.paths.runner.clone();
    std::fs::set_permissions(&both, std::os::unix::fs::PermissionsExt::from_mode(0o700)).unwrap();
    let paths = Paths { runner: both.clone(), run: both };
    let only = server::only_one(&paths).unwrap().expect("nobody has it");
    assert!(server::only_one(&paths).unwrap().is_none(), "and now somebody has");
    assert_eq!(server::mismatch(&paths), None);
    drop(only);
    assert!(server::only_one(&paths).unwrap().is_some());
}

/// Somebody has a lock, and what the file says is not what a supervisor writes. Nothing is taken for granted.
#[test]
fn a_lock_whose_holder_cannot_be_read_is_said_to_be_one() {
    let h = Home::new();
    for lock in [h.paths.lock(), h.paths.records_lock()] {
        assert_eq!(server::mismatch(&h.paths), None);
        std::fs::write(&lock, "{\"pid\": 4").unwrap();
        let held = std::fs::File::open(&lock).unwrap();
        held.lock().unwrap();
        let why = server::mismatch(&h.paths).expect("it is held");
        assert!(why.contains("cannot be read") && why.contains(lock.to_str().unwrap()), "{why}");
        let began = Instant::now();
        let e = Client::ensure_within(&h.paths, Path::new("/usr/bin/false"), S5).err().expect("there is no supervisor to be had");
        assert!(e.contains("cannot be read") && began.elapsed() < Duration::from_secs(3), "{e}");
        drop(held);
        std::fs::remove_file(&lock).unwrap();
    }
}

/// A supervisor writes who it is into both of its locks. Where the name of one leads to another file, or is no
/// file, that would be written over something of somebody's. It is refused for either lock, before a byte is
/// changed in either, and with the names free the two locks are what they were.
#[test]
fn a_lock_that_is_a_link_or_no_file_is_refused_and_nothing_is_written() {
    let h = Home::new();
    let kept = h.dir.path().join("somebodys-notes");
    let nothing = h.dir.path().join("not-there");
    h.made(&kept);
    let written = |p: &Path| std::fs::read(p).is_ok_and(|t| !t.is_empty());
    for (lock, other) in [(h.paths.records_lock(), h.paths.lock()), (h.paths.lock(), h.paths.records_lock())] {
        for kind in ["a link", "a second name", "a link to nothing", "a folder", "a pipe"] {
            let what = format!("{kind} at {}", lock.display());
            std::fs::write(&kept, "kept as it is").unwrap();
            match kind {
                "a link" => std::os::unix::fs::symlink(&kept, &lock).unwrap(),
                "a second name" => std::fs::hard_link(&kept, &lock).unwrap(),
                "a link to nothing" => std::os::unix::fs::symlink(&nothing, &lock).unwrap(),
                "a folder" => std::fs::create_dir(&lock).unwrap(),
                _ => assert!(guard::tool("mkfifo").arg(&lock).status().unwrap().success()),
            }
            let (tx, rx) = std::sync::mpsc::channel();
            let paths = h.paths.clone();
            std::thread::spawn(move || tx.send(server::only_one(&paths).map(|o| o.is_some()).map_err(|e| e.to_string())));
            let e = rx.recv_timeout(S5).unwrap_or_else(|_| panic!("{what}: it waits")).expect_err(&what);
            assert!(e.contains(lock.to_str().unwrap()), "{what}: {e}");
            assert_eq!(std::fs::read_to_string(&kept).unwrap(), "kept as it is", "{what}");
            assert!(!nothing.exists() && !written(&other), "{what}: something was written");
            if kind == "a folder" { std::fs::remove_dir(&lock) } else { std::fs::remove_file(&lock) }.unwrap();
            let _ = std::fs::remove_file(&other);
        }
    }
    let only = server::only_one(&h.paths).unwrap().expect("nobody has it");
    let me = format!("\"pid\":{}", std::process::id());
    for lock in [h.paths.records_lock(), h.paths.lock()] {
        assert!(std::fs::read_to_string(&lock).unwrap().contains(&me), "{}", lock.display());
    }
    assert!(server::only_one(&h.paths).unwrap().is_none(), "the socket's lock is held");
    let run = h.dir.path().join("another-run");
    std::fs::create_dir(&run).unwrap();
    let elsewhere = Paths { runner: h.paths.runner.clone(), run };
    assert!(server::only_one(&elsewhere).is_err(), "the lock of the records is held");
    drop(only);
    assert!(server::only_one(&h.paths).unwrap().is_some());
}

/// Who has a lock is one short line. A held file that is far longer is not read to its end to find one in it: it
/// says nothing that can be believed, and that is what is told.
#[test]
fn a_held_lock_is_read_no_further_than_a_holder_is_long() {
    let h = Home::new();
    let elsewhere = h.dir.path().join("another-folder");
    let who = json!({"pid": 4, "runner": elsewhere, "run": elsewhere}).to_string();
    for lock in [h.paths.lock(), h.paths.records_lock()] {
        std::fs::write(&lock, &who).unwrap();
        let held = std::fs::File::open(&lock).unwrap();
        held.lock().unwrap();
        let why = server::mismatch(&h.paths).expect("it is held");
        assert!(why.contains("(pid 4)"), "a holder of the usual length is read: {why}");
        // The same holder behind a megabyte of blanks, which whoever reads all of it takes for the same.
        std::fs::write(&lock, format!("{}{who}", " ".repeat(1 << 20))).unwrap();
        let why = server::mismatch(&h.paths).expect("it is held");
        assert!(why.contains("cannot be read") && why.contains(lock.to_str().unwrap()), "{why}");
        drop(held);
        std::fs::remove_file(&lock).unwrap();
    }
}

/// The programs that run with `home` as their home, by their numbers. It asks nothing of the programs of other
/// tests or of whoever runs them, though they are the same file. Linux shows a process's environment to its
/// user; elsewhere this finds none, and what was made in the home has to say it.
fn programs_of(home: &Path) -> Vec<u32> {
    let theirs = format!("HOME={}", home.display());
    let mut found = vec![];
    for entry in std::fs::read_dir("/proc").into_iter().flatten().flatten() {
        let Some(pid) = entry.file_name().to_str().and_then(|n| n.parse::<u32>().ok()) else { continue };
        let around = std::fs::read(entry.path().join("environ")).unwrap_or_default();
        if around.split(|b| *b == 0).any(|v| v == theirs.as_bytes()) {
            found.push(pid);
        }
    }
    found
}

/// The app's look at the control plane: whether a supervisor runs, and what it has. A plain status starts one
/// where none runs. This one starts none and makes nothing: no folder, no lock, no socket, no line of a log.
#[test]
fn a_status_that_only_looks_starts_no_supervisor_and_makes_nothing() {
    let all = |home: &Path| {
        let o = guard::tool("find").arg(home).output().unwrap();
        assert!(o.status.success());
        let mut names: Vec<String> = String::from_utf8_lossy(&o.stdout).lines().map(String::from).collect();
        names.sort();
        names
    };
    let b = Desk::new(Home::new());
    // A home that has nothing of Dojo's, not even the folders.
    let bare = guard::new_home();
    let was = all(bare.path());
    let o = guard::command(bare.path(), DOJO_RUNNER).args(["status", "--if-running", "--json"]).output().unwrap();
    // The line that the app's tests read as their fixture, byte for byte.
    assert_eq!((o.status.code(), String::from_utf8_lossy(&o.stdout).as_ref()), (Some(0), include_str!("contract/look-none.json")), "{o:?}");
    assert_eq!((all(bare.path()), programs_of(bare.path())), (was.clone(), vec![]), "a look made or started something");
    // The option is for a status. With a command that starts a supervisor, or is one, it starts none: whoever
    // put it there meant to look.
    for command in ["ensure", "supervise", "list", "shutdown"] {
        let mut asked = guard::command(bare.path(), DOJO_RUNNER).args([command, "--if-running"]).spawn().unwrap();
        let until = Instant::now() + S5;
        while asked.try_wait().unwrap().is_none() && Instant::now() < until {
            std::thread::sleep(Duration::from_millis(10));
        }
        let ended = asked.try_wait().unwrap().and_then(|s| s.code());
        let ran = programs_of(bare.path());
        let _ = asked.kill();
        let _ = asked.wait();
        // What it started in this test's own home ends here, whatever the test says of it next.
        for pid in programs_of(bare.path()) {
            let _ = nix::sys::signal::kill(nix::unistd::Pid::from_raw(pid as i32), nix::sys::signal::SIGKILL);
        }
        assert_eq!((ended, all(bare.path()), ran), (Some(2), was.clone(), vec![]), "{command} --if-running");
    }
    // The same in a home with its folders, and in words.
    let was = all(b.h.dir.path());
    assert_eq!(b.json(&["status", "--if-running"]), (0, json!({"supervisor": null})));
    let o = b.run(&["status", "--if-running"]);
    assert_eq!((o.status.code(), String::from_utf8_lossy(&o.stdout).as_ref()), (Some(0), "no supervisor runs\n"));
    assert_eq!((all(b.h.dir.path()), programs_of(b.h.dir.path())), (was, vec![]), "a look made or started something");
    for p in [b.h.paths.lock(), b.h.paths.records_lock(), b.h.paths.socket(), b.h.paths.run.join("supervisor.err")] {
        assert!(p.symlink_metadata().is_err(), "{}", p.display());
    }
    // One that runs is shown as a plain status shows it.
    assert_eq!(b.json(&["ensure"]).0, 0);
    // Beside it, where it listens: the app watches its readings there.
    let ((code, looked), (_, plain)) = (b.json(&["status", "--if-running"]), b.json(&["status"]));
    let keys = |v: &Value| v.as_object().unwrap().keys().filter(|k| *k != "socket").cloned().collect::<Vec<_>>();
    assert_eq!((code, &looked["supervisor"]["pid"], keys(&looked)), (0, &plain["supervisor"]["pid"], keys(&plain)));
    assert_eq!((&looked["socket"], &plain["socket"]), (&json!(b.h.paths.socket()), &Value::Null));
    // A plain status starts a supervisor, as it did.
    assert_eq!(b.json(&["shutdown"]).0, 0);
    let until = Instant::now() + S5;
    while server::is_taken(&b.h.paths) && Instant::now() < until {
        std::thread::sleep(Duration::from_millis(10));
    }
    assert!(!server::is_taken(&b.h.paths));
    assert_eq!(b.json(&["status"]).0, 0);
    assert!(server::is_taken(&b.h.paths), "a plain status starts one");
}

/// What `f` gives, on a thread that is left behind when it waits for good.
fn in_time<T: Send + 'static>(what: &str, f: impl FnOnce() -> T + Send + 'static) -> T {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || tx.send(f()));
    rx.recv_timeout(S5).unwrap_or_else(|_| panic!("{what}: it waits"))
}

/// Whoever looks for a supervisor reads its locks, before any supervisor is started. A pipe under that name held
/// it up for good, and through a link it read another file. A look takes what a supervisor takes as its lock and
/// nothing else, says which name it is, and makes and changes nothing.
#[test]
fn a_client_that_looks_is_not_held_up_or_led_away_by_a_lock_that_is_no_file() {
    let h = Home::new();
    let kept = h.dir.path().join("somebodys-notes");
    let nothing = h.dir.path().join("not-there");
    h.made(&kept);
    for (lock, other) in [(h.paths.records_lock(), h.paths.lock()), (h.paths.lock(), h.paths.records_lock())] {
        for kind in ["a pipe", "a link", "a second name", "a link to nothing", "a folder"] {
            let what = format!("{kind} at {}", lock.display());
            let name = lock.to_str().unwrap().to_string();
            std::fs::write(&kept, "kept as it is").unwrap();
            match kind {
                "a link" => std::os::unix::fs::symlink(&kept, &lock).unwrap(),
                "a second name" => std::fs::hard_link(&kept, &lock).unwrap(),
                "a link to nothing" => std::os::unix::fs::symlink(&nothing, &lock).unwrap(),
                "a folder" => std::fs::create_dir(&lock).unwrap(),
                _ => assert!(guard::tool("mkfifo").arg(&lock).status().unwrap().success()),
            }
            let paths = h.paths.clone();
            let why = in_time(&what, move || server::mismatch(&paths)).unwrap_or_else(|| panic!("{what}: nothing is said of it"));
            assert!(why.contains(&name), "{what}: {why}");
            let paths = h.paths.clone();
            assert!(!in_time(&what, move || server::is_taken(&paths)), "{what}: nobody has it");
            // The two ways a client looks, at once: each gives it a second to go away.
            if matches!(kind, "a pipe" | "a link") {
                let (one, two, began) = (h.paths.clone(), h.paths.clone(), Instant::now());
                let looking = std::thread::spawn(move || Client::find(&one).map(|c| c.is_some()));
                let no_program = Path::new("/usr/bin/false");
                let asked = in_time(&what, move || Client::ensure_within(&two, no_program, S5).err());
                let found = in_time(&what, move || looking.join().unwrap());
                for e in [asked.expect("there is no supervisor to be had"), found.expect_err("nobody can tell")] {
                    assert!(e.contains(&name) && began.elapsed() < Duration::from_secs(3), "{what}: {e} {:?}", began.elapsed());
                }
            }
            assert_eq!(std::fs::read_to_string(&kept).unwrap(), "kept as it is", "{what}");
            let made = [&nothing, &other, &h.paths.run.join("supervisor.err"), &h.paths.socket()].map(|p| p.symlink_metadata().is_ok());
            assert_eq!(made, [false; 4], "{what}: a look made something");
            if kind == "a folder" { std::fs::remove_dir(&lock) } else { std::fs::remove_file(&lock) }.unwrap();
        }
    }
    assert_eq!(server::mismatch(&h.paths), None);
}

/// What a supervisor says that could not start goes into a file in the run folder, and a client that got none
/// reads it back. A pipe under that name held the client up for good, a link led the words into another file, and
/// that other file was shown to whoever asked. Only a file of its own is written and read, and of a long one the
/// end.
#[test]
fn what_a_supervisor_said_is_written_and_read_in_a_file_of_its_own_only() {
    let h = Home::new();
    let (said, kept, nothing) = (h.paths.run.join("supervisor.err"), h.dir.path().join("somebodys-notes"), h.dir.path().join("not-there"));
    for p in [&said, &kept] {
        h.made(p);
    }
    // The shell is no supervisor: it looks for a script named supervise, says that there is none, and ends.
    let shell = Path::new("/bin/sh");
    let ask = move |what: &str, paths: Paths| {
        let began = Instant::now();
        let e =
            in_time(what, move || Client::ensure_within(&paths, shell, Duration::from_secs(1)).err()).expect("the shell is no supervisor");
        assert!(
            e.contains("no supervisor could be reached") && began.elapsed() < Duration::from_secs(3),
            "{what}: {e} {:?}",
            began.elapsed()
        );
        e
    };
    for kind in ["a pipe", "a link", "a second name", "a link to nothing"] {
        std::fs::write(&kept, "kept as it is\n").unwrap();
        match kind {
            "a link" => std::os::unix::fs::symlink(&kept, &said).unwrap(),
            "a second name" => std::fs::hard_link(&kept, &said).unwrap(),
            "a link to nothing" => std::os::unix::fs::symlink(&nothing, &said).unwrap(),
            _ => assert!(guard::tool("mkfifo").arg(&said).status().unwrap().success()),
        }
        let e = ask(kind, h.paths.clone());
        assert!(!e.contains("kept as it is"), "{kind}: another file is shown: {e}");
        assert_eq!(std::fs::read_to_string(&kept).unwrap(), "kept as it is\n", "{kind}");
        assert!(!nothing.exists(), "{kind}");
        std::fs::remove_file(&said).unwrap();
    }
    let e = ask("a file of its own", h.paths.clone());
    assert!(e.contains("supervise"), "what the shell said is read back: {e}");
    std::fs::write(&said, format!("{}\nthe word before the last\n", "x".repeat(1 << 20))).unwrap();
    let e = ask("a long file", h.paths.clone());
    assert!(e.len() < 100_000 && e.contains("the word before the last") && e.contains("supervise"), "{} bytes", e.len());
}

/// A supervisor that starts empties that file: what was wrong with an earlier start is not what is wrong now.
/// Through a link it emptied another file.
#[test]
fn a_supervisor_that_starts_empties_no_file_but_its_own() {
    let b = Desk::new(Home::new());
    let (said, kept) = (b.h.paths.run.join("supervisor.err"), b.h.dir.path().join("somebodys-notes"));
    for p in [&said, &kept] {
        b.h.made(p);
    }
    std::fs::write(&kept, "kept as it is\n").unwrap();
    std::os::unix::fs::symlink(&kept, &said).unwrap();
    assert_eq!(b.json(&["ensure"]).0, 0);
    assert_eq!(std::fs::read_to_string(&kept).unwrap(), "kept as it is\n");
    assert_eq!(b.json(&["shutdown"]).0, 0);
    std::fs::remove_file(&said).unwrap();
    std::fs::write(&said, "from an earlier start\n").unwrap();
    assert_eq!(b.json(&["ensure"]).0, 0);
    assert_eq!(std::fs::read_to_string(&said).unwrap(), "");
}

/// One that answers a little at a time is never silent for long, and never done.
#[test]
fn a_supervisor_that_answers_slowly_holds_nobody_up() {
    let h = Home::new();
    h.made(&h.paths.socket());
    let l = std::os::unix::net::UnixListener::bind(h.paths.socket()).unwrap();
    std::thread::spawn(move || {
        for mut s in l.incoming().flatten() {
            while s.write_all(b" ").is_ok() {
                std::thread::sleep(Duration::from_millis(50));
            }
        }
    });
    let began = Instant::now();
    let why = Client::ensure_within(&h.paths, Path::new("/usr/bin/false"), Duration::from_secs(1)).err().unwrap();
    assert!(why.contains("no supervisor could be reached") && began.elapsed() < Duration::from_secs(3), "{why} {:?}", began.elapsed());
}

/// The same when it takes no connection at all: as many wait already as may.
#[test]
fn a_supervisor_whose_queue_is_full_holds_nobody_up() {
    let h = Home::new();
    h.made(&h.paths.socket());
    let listener = std::os::unix::net::UnixListener::bind(h.paths.socket()).unwrap();
    // Exercise a full listen queue even when the process has fewer descriptors than
    // the kernel's default backlog. Exhausting the descriptor limit proves nothing.
    use nix::sys::socket::{Backlog, listen};
    listen(&listener, Backlog::new(4).unwrap()).unwrap();
    let all = Arc::new(std::sync::Mutex::new(vec![]));
    let (n, socket, (tx, refused)) = (all.clone(), h.paths.socket(), std::sync::mpsc::channel());
    std::thread::spawn(move || {
        loop {
            match std::os::unix::net::UnixStream::connect(&socket) {
                Ok(s) => n.lock().unwrap().push(s),
                Err(e) => return tx.send(e.kind()),
            }
        }
    });
    let mut had = usize::MAX;
    while had != all.lock().unwrap().len() {
        had = all.lock().unwrap().len();
        std::thread::sleep(Duration::from_millis(300));
    }
    // Linux lets the next one wait, and a Mac refuses it. Anything else, such as no more files for this process,
    // would say nothing about the queue.
    let last = refused.try_recv().ok();
    let full = if cfg!(target_os = "linux") { None } else { Some(std::io::ErrorKind::ConnectionRefused) };
    assert_eq!(last, full, "after {had} connections");
    assert!(had > 0);
    let began = Instant::now();
    let why = Client::ensure_within(&h.paths, Path::new("/usr/bin/false"), Duration::from_secs(1)).err().unwrap();
    assert!(why.contains("no supervisor could be reached") && began.elapsed() < Duration::from_secs(3), "{why} {:?}", began.elapsed());
}

/// The command lines of other people's programs are in that list, and the output of a test is sent around.
#[test]
fn a_list_of_processes_that_cannot_be_read_is_not_shown() {
    let me = std::process::id();
    let list = format!("    1     0 /sbin/init --key=secret-1\n{me} 1 a test\n  77 {me} sleep 60\n  78 {me}\n 79 1 other --key=secret-2\n");
    let read = |all: &str, well| children_in(all, well, &me.to_string());
    let pair = |a: &str, b: &str| (a.to_string(), b.to_string());
    assert_eq!(read(&list, true).unwrap(), [pair("77", "sleep 60"), pair("78", "")]);
    for e in [read(&list, false).unwrap_err(), read("1 0 /sbin/init --key=secret-1\n", true).unwrap_err()] {
        assert!(e.contains("ps does not say") && !e.contains("secret") && !e.contains("init") && !e.contains("sleep"), "{e}");
    }
}

/// `shutdown` looks for one to end, and that one ends in the same moment. It starts no other in its place.
#[test]
fn looking_for_a_supervisor_starts_none() {
    let h = Home::new();
    h.made(&h.paths.socket());
    let only = server::only_one(&h.paths).unwrap().unwrap();
    let l = std::os::unix::net::UnixListener::bind(h.paths.socket()).unwrap();
    let paths = h.paths.clone();
    let looking = std::thread::spawn(move || Client::find(&paths).map(|c| c.is_some()));
    // It has taken the connection, and is gone before it answers.
    let s = l.accept().unwrap();
    drop((l, only));
    drop(s);
    assert_eq!(looking.join().unwrap(), Ok(false));
}

/// Whatever has the socket takes a connection and says nothing. It may be a supervisor that hangs.
#[test]
fn a_supervisor_that_never_answers_holds_nobody_up() {
    let h = Home::new();
    h.made(&h.paths.socket());
    let l = std::os::unix::net::UnixListener::bind(h.paths.socket()).unwrap();
    let paths = h.paths.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || tx.send(Client::ensure_within(&paths, Path::new("/usr/bin/false"), Duration::from_secs(1)).err()));
    let why = rx.recv_timeout(S5).expect("it waits for an answer").expect("there is no supervisor");
    assert!(why.contains("no supervisor could be reached"), "{why}");
    drop(l);
}

/// Whoever asks for the end may not read any more. The supervisor ends all the same.
#[test]
fn a_shutdown_waits_for_no_reader() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    assert_eq!(b.json(&["start", "a", "--profile", "a"]).0, 0);
    let (pid, id) = (b.supervisor_pid(), b.instance("a")["instance_id"].as_str().unwrap().to_string());
    let folder = b.h.paths.logs().join(&id);
    let log = std::fs::read_dir(folder).unwrap().next().unwrap().unwrap().path();
    std::fs::OpenOptions::new().append(true).open(log).unwrap().write_all(format!("{}\n", "x".repeat(999)).repeat(900).as_bytes()).unwrap();
    let mut s = UnixStream::connect(b.h.paths.socket()).unwrap();
    let ask = |op: &str, params: Value| format!("{}\n", json!({"schema": "dojo.runner.v1", "id": op, "op": op, "params": params}));
    // Larger than what the connection holds, so this answer stands in the way of every later one.
    s.write_all(ask("instance.logs", json!({"instance_id": id, "lines": 900})).as_bytes()).unwrap();
    std::thread::sleep(Duration::from_millis(500));
    s.write_all(ask("supervisor.shutdown", json!({"stop_instances": true})).as_bytes()).unwrap();
    let end = Instant::now() + Duration::from_secs(10);
    while alive(pid) && Instant::now() < end {
        std::thread::sleep(Duration::from_millis(50));
    }
    let left = alive(pid);
    drop(s);
    assert!(!left, "it waits for somebody to read");
}

/// A folder that somebody else uses too is not taken over.
#[test]
fn a_run_folder_that_is_open_to_others_is_refused_and_left_as_it_is() {
    let b = Desk::new(Home::new());
    let mine = b.h.dir.path().join("shared");
    std::fs::create_dir(&mine).unwrap();
    b.h.made(&mine);
    std::fs::set_permissions(&mine, std::fs::Permissions::from_mode(0o755)).unwrap();
    let paths = Paths { runner: b.h.paths.runner.clone(), run: mine.clone() };
    let e = paths.prepare().unwrap_err();
    assert!(e.contains("chmod 700") && e.contains("shared"), "{e}");
    assert_eq!(std::fs::metadata(&mine).unwrap().permissions().mode() & 0o777, 0o755);
    std::fs::set_permissions(&mine, std::fs::Permissions::from_mode(0o700)).unwrap();
    paths.prepare().unwrap();
}

/// What `guard` promises holds only while every program is made there. This looks for the words that would make
/// one elsewhere, and at what one program gets. It does not see every start while the tests run.
#[test]
fn no_test_has_the_words_to_start_a_program_without_the_guard() {
    let here = Path::new(env!("CARGO_MANIFEST_DIR"));
    let text = |p: &str| std::fs::read_to_string(here.join(p)).unwrap();
    let mut looked = 0;
    for f in walk(&here.join("tests")).into_iter().chain(walk(&here.join("src"))) {
        let name = f.strip_prefix(here).unwrap().to_str().unwrap().to_string();
        let all = text(&name);
        // In the program's own files, only what their tests do.
        let part = if name.starts_with("src") { all.split_once("mod tests {").map_or("", |(_, t)| t) } else { &all };
        looked += 1;
        if name == "tests/common/guard.rs" {
            assert_eq!(part.matches(concat!("Command::", "new(")).count(), 1, "{name}");
            continue;
        }
        for never in [concat!("Command::", "new("), concat!("env(\"", "HOME\""), concat!("env(\"", "DOJO_RUNNER_RUN_DIR\"")] {
            assert!(!part.contains(never), "{name} has {never}...");
        }
    }
    assert!(looked > 18, "{looked}");
    // And it is as said: nothing of this process goes along.
    let home = guard::new_home();
    let o = guard::command(home.path(), "/usr/bin/env").output().unwrap();
    let mut names: Vec<_> = String::from_utf8(o.stdout).unwrap().lines().map(|l| l.split('=').next().unwrap().to_string()).collect();
    names.sort();
    assert_eq!(names, ["DOJO_RUNNER_RUN_DIR", "DOJO_RUNNER_TEST", "HOME", "PATH", "SHELL"]);
}

/// Nothing is started for it, and nothing is ended that is not there.
#[test]
fn where_and_shutdown_start_no_supervisor() {
    let b = Desk::new(Home::new());
    let text = |o: Output| String::from_utf8(o.stdout).unwrap();
    let dojo = b.h.dir.path().join(".dojo");
    let said = format!("runner {d}/runner-control\nrun {d}/run\nsocket {d}/run/runner.sock\n", d = dojo.display());
    assert_eq!(text(b.run(&["where"])), said);
    let dirs = json!({"runner":dojo.join("runner-control"), "run":dojo.join("run"), "socket":dojo.join("run/runner.sock")});
    assert_eq!(b.json(&["where"]), (0, dirs));
    assert_eq!(b.run(&["where", "--no-wait"]).status.code(), Some(2));
    assert_eq!(b.run(&["where", "extra"]).status.code(), Some(2));
    let mut c = b.command(&["where"]);
    assert_eq!(text(c.env_remove("DOJO_RUNNER_RUN_DIR").output().unwrap()), said, "the folder without the variable");
    assert_eq!(b.json(&["shutdown", "--stop-instances"]), (0, json!({})));
    assert!(!b.h.paths.lock().exists() && !b.h.paths.socket().exists());
}

/// The client library and the objects read each other's JSON.
#[test]
fn the_client_reads_what_the_supervisor_writes() {
    let b = Desk::new(Home::new());
    b.json(&["ensure"]);
    let mut c = Client::open(&b.h.paths).unwrap();
    let v = c.ask("status", json!({})).unwrap().unwrap();
    for key in ["supervisor", "instances", "endpoints", "operations"] {
        assert!(v.get(key).is_some(), "{key}");
    }
    let s: SupervisorInfo = serde_json::from_value(v["supervisor"].clone()).unwrap();
    assert_eq!((s.protocol, s.pid), (PROTOCOL, b.supervisor_pid()));
    assert_eq!(c.ask("operation.get", json!({"operation_id": "x"})).unwrap().unwrap_err().code, Code::NotFound);
}

#[test]
fn a_stream_ends_when_asked_and_the_others_on_the_connection_go_on() {
    let b = Desk::new(Home::new());
    b.h.profile("a", json!({}), json!({}));
    b.json(&["ensure"]);
    let mut s = UnixStream::connect(b.h.paths.socket()).unwrap();
    s.set_read_timeout(Some(S5)).unwrap();
    let mut r = BufReader::new(s.try_clone().unwrap());
    let mut read = || {
        let mut t = String::new();
        r.read_line(&mut t).unwrap();
        serde_json::from_str::<Value>(&t).unwrap()
    };
    let mut ask = |id: &str, op: &str, params: Value| {
        s.write_all(format!("{}\n", json!({"schema": SCHEMA, "id": id, "op": op, "params": params})).as_bytes()).unwrap();
        loop {
            let v = read();
            if v["event"].is_null() {
                assert_eq!((&v["id"], &v["ok"]), (&json!(id), &json!(true)), "{v}");
                return;
            }
        }
    };
    ask("one", "watch", json!({}));
    ask("two", "watch", json!({}));
    ask("3", "stream.end", json!({"stream": "one"}));
    // It may be in the middle of a look at the state.
    std::thread::sleep(Duration::from_millis(500));
    ask("4", "instance.start", json!({"name": "a", "profile": "a"}));
    let mut seen = vec![];
    loop {
        let v = read();
        seen.push(v["id"].clone());
        if v["event"] == json!("operation") && v["data"]["phase"] == json!("done") {
            break;
        }
    }
    assert!(seen.iter().all(|id| *id == json!("two")), "{seen:?}");
}

#[test]
fn profile_commands_keep_revisions_and_reject_stale_or_invalid_edits() {
    let d = Desk::new(Home::new());
    let file = d.h.dir.path().join("import.json");
    let path = file.to_str().unwrap();
    let mut profile = json!({"schema":"dojo.runner.profile.v1","profile_id":"sample","model":{"path":"/models/a b.gguf"}});
    std::fs::write(&file, profile.to_string()).unwrap();
    d.h.made(&file);
    assert_eq!(d.json(&["profile", "list"]).1["profiles"], json!([]));
    let save = ["profile", "save", path];
    assert_eq!(d.json(&save).1["revision"], 1);
    let stored = d.h.paths.profiles().join("sample.json");
    assert_eq!(std::fs::metadata(&stored).unwrap().permissions().mode() & 0o777, 0o600);
    assert_eq!(d.json(&save).1["code"], "profile_conflict");
    profile["revision"] = json!(1);
    std::fs::write(&file, profile.to_string()).unwrap();
    let edits = ["profile", "set", "sample", "server.slots=2", "server.kv=q8", "name=Small model"];
    let result = d.json(&edits).1;
    assert_eq!(result["revision"], 2);
    assert_eq!(d.json(&save).1["code"], "profile_conflict");
    assert_eq!(d.json(&["profile", "list"]).1["profiles"][0]["profile_id"], "sample");
    let view = d.json(&["profile", "resolve", "sample"]).1;
    assert_eq!(view["args"], json!(["-m", "/models/a b.gguf", "--kv", "q8", "--parallel", "2"]));
    assert_eq!(view["model_present"], false);
    assert_eq!(d.json(&["list"]).1["instances"], json!([]));
    for field in ["server.slots=0", "server.port=12345", "server.extra=--flag", "profile_id=other", "revision=0", "model.path=x"] {
        assert_ne!(d.json(&["profile", "set", "sample", field]).0, 0, "{field}");
        assert_eq!(d.json(&["profile", "show", "sample"]).1, result);
    }
    assert_eq!(d.json(&["profile", "delete", "sample"]).0, 0);
    assert!(!stored.exists());
    assert_eq!(d.json(&["profile", "show", "sample"]).1["code"], "not_found");
}

#[test]
fn roles_are_persistent_and_only_reference_known_targets() {
    let h = Home::new();
    h.profile("one", json!({}), json!({}));
    h.profile("two", json!({}), json!({}));
    let d = Desk::new(h);
    let list = || d.json(&["role", "list"]).1;
    let empty = list();
    assert_eq!(d.json(&["role", "resolve", "pi"]).1["code"], "role_not_set");
    assert_eq!(empty["revision"], 0);
    assert_eq!(empty["harness_roles"]["deshi"], "primary");
    let set = ["role", "set", "primary", "--profile", "one"];
    assert_eq!(d.json(&set).1["revision"], 1);
    assert_eq!(d.json(&["role", "default", "deshi", "helper"]).0, 0);
    assert_eq!(d.json(&["role", "set", "helper", "--profile", "two"]).0, 0);
    let had = list();
    assert_eq!(had["revision"], 3);
    assert_eq!(had["roles"]["primary"]["profile_id"], "one");
    assert_eq!(had["roles"]["helper"]["profile_id"], "two");
    assert_eq!(had["harness_roles"]["deshi"], "helper");
    assert_eq!(had["harness_roles"]["pi"], "primary");
    assert_eq!(d.json(&["status"]).1["roles"], had);
    assert_eq!(d.json(&["profile", "delete", "one"]).1["code"], "profile_in_use");
    for args in [
        &["role", "clear", "primary"][..],
        &["role", "default", "other", "helper"],
        &["role", "set", "helper", "--profile", "missing"],
        &["role", "set", "primary", "--endpoint", "unknown"],
        &["role", "set", "primary", "--profile", "two", "--revision", "1"],
    ] {
        assert_ne!(d.run(args).status.code(), Some(0));
        assert_eq!(list(), had);
    }
    assert_eq!(d.json(&["shutdown"]).0, 0);
    assert_eq!(list(), had);
    assert_eq!(d.json(&["role", "clear", "helper"]).0, 0);
    assert_eq!(list()["roles"]["helper"], Value::Null);
    assert_eq!(d.json(&["profile", "delete", "two"]).0, 0);
    assert_eq!(d.json(&["list"]).1["instances"], json!([]));
}
