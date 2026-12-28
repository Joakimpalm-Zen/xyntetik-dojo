//! The local socket: one line for each message.
use crate::contract::*;
use crate::limits::{HOLDER_MAX, LINE_MAX, LOG_LINES_MAX};
use crate::setup::{Open, Paths, open_own};
use crate::supervisor::{Supervisor, Told, Topic};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::os::unix::fs::PermissionsExt;
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

/// What a supervisor writes into both of its locks: where it is to be found.
#[derive(Debug, Serialize, Deserialize)]
struct Holder {
    pid: u32,
    runner: PathBuf,
    run: PathBuf,
}

/// How long to try for the socket's lock. Who only looks whether it is held has it for an instant (`is_held`).
const LOOKED_AT: Duration = Duration::from_millis(200);
/// How long a supervisor may take to let go of one lock after the other.
const ENDING: Duration = Duration::from_secs(1);

fn same_place(a: &Path, b: &Path) -> bool {
    let real = |p: &Path| p.canonicalize().unwrap_or_else(|_| p.to_path_buf());
    real(a) == real(b)
}

/// The lock, when somebody has it. Only what a supervisor would take as its lock is looked at (`open_lock`).
fn held(lock: &Path) -> Option<File> {
    open_lock(lock, false).ok().filter(|f| matches!(f.try_lock_shared(), Err(std::fs::TryLockError::WouldBlock)))
}

fn is_held(lock: &Path) -> bool {
    held(lock).is_some()
}

/// Who has the lock, if somebody does and has written it down. Read from the file that was found held, and not
/// from whatever has its name a moment later. No further than a holder is long: a longer file is none, and is
/// not read to its end to find that out.
fn holder(lock: &Path) -> Option<Holder> {
    let mut text = vec![];
    held(lock)?.take(HOLDER_MAX + 1).read_to_end(&mut text).ok()?;
    (text.len() as u64 <= HOLDER_MAX).then(|| serde_json::from_slice(&text).ok()).flatten()
}

/// The supervisor of these records has its socket somewhere else, or that of this socket has other records.
/// Neither may be used in place of the one that was asked for, and no other can be started beside it.
pub fn mismatch(paths: &Paths) -> Option<String> {
    for lock in [paths.lock(), paths.records_lock()] {
        // No file there is a lock that nobody has. Anything else that cannot be looked at may be held or not.
        if let Err(e) = open_lock(&lock, false)
            && e.kind() != io::ErrorKind::NotFound
        {
            return Some(e.to_string());
        }
        // It writes it right after it has the lock, so whoever looks gives it a moment.
        if is_held(&lock) && holder(&lock).is_none() && is_held(&lock) {
            return Some(format!(
                "a supervisor has the lock {}, and what that file says of it cannot be read. End that supervisor: nobody can tell which \
                 records it has",
                lock.display()
            ));
        }
    }
    if let Some(h) = holder(&paths.lock()).filter(|h| !same_place(&h.runner, &paths.runner)) {
        return Some(format!(
            "the supervisor (pid {}) with its socket in {} has the records in {}, and not those in {}. Set DOJO_RUNNER_RUN_DIR to another folder",
            h.pid,
            paths.run.display(),
            h.runner.display(),
            paths.runner.display()
        ));
    }
    let h = holder(&paths.records_lock())?;
    // With the same folder, its socket is gone or it is ending. Both are for whoever waits for it.
    (!same_place(&h.run, &paths.run)).then(|| taken(paths, Some(h)))
}

fn taken(paths: &Paths, by: Option<Holder>) -> String {
    let records = paths.runner.display();
    match by {
        Some(h) => format!(
            "a supervisor (pid {}) has the records in {records}, and its socket is in {run}. Use it with DOJO_RUNNER_RUN_DIR={run}, or end it first",
            h.pid,
            run = h.run.display()
        ),
        None => format!("another supervisor has the records in {records}"),
    }
}

/// The locks of the one supervisor: of the records, which are the home's, and of the socket. One home with two
/// run folders has one set of records, and two homes can name one run folder.
pub struct OnlyOne {
    // In this order they are let go of: whoever then finds the socket free finds the records free too.
    _records: File,
    _socket: File,
}

/// A lock, opened to be looked at, or with `make` to be written into, and made if there is none. Only a file of
/// Dojo's own is taken (`open_own`): who the supervisor is would be written into whatever a link leads to, and
/// whoever looks would read another file, or wait at a pipe for good.
fn open_lock(p: &Path, make: bool) -> io::Result<File> {
    open_own(p, if make { Open::Write } else { Open::Look })
}

/// None when another supervisor has the socket. An error when one has the records and its socket elsewhere, and
/// when one of the two locks is no file of its own (`open_lock`): both are looked at before either is written.
pub fn only_one(paths: &Paths) -> io::Result<Option<OnlyOne>> {
    let open = |p: &Path| open_lock(p, true);
    let got = |f: &File, patience: Duration| {
        let until = Instant::now() + patience;
        loop {
            match f.try_lock() {
                Ok(()) => return Ok(true),
                Err(std::fs::TryLockError::WouldBlock) if Instant::now() >= until => return Ok(false),
                Err(std::fs::TryLockError::WouldBlock) => std::thread::sleep(Duration::from_millis(5)),
                Err(std::fs::TryLockError::Error(e)) => return Err(e),
            }
        }
    };
    let (records, socket) = (open(&paths.records_lock())?, open(&paths.lock())?);
    if !got(&socket, LOOKED_AT)? {
        return Ok(None);
    }
    if !got(&records, ENDING)? {
        return Err(io::Error::other(taken(paths, holder(&paths.records_lock()))));
    }
    let me = serde_json::to_vec(&Holder { pid: std::process::id(), runner: paths.runner.clone(), run: paths.run.clone() })?;
    for mut f in [&records, &socket] {
        f.set_len(0)?;
        f.write_all(&me)?;
    }
    Ok(Some(OnlyOne { _records: records, _socket: socket }))
}

/// Whether a supervisor has the socket. It makes no file where there is none.
pub fn is_taken(paths: &Paths) -> bool {
    is_held(&paths.lock())
}

/// Answer clients until the supervisor is over.
pub fn serve(sup: Arc<Supervisor>, paths: &Paths, _only: OnlyOne) -> io::Result<()> {
    let socket = paths.socket();
    // Whoever holds the lock owns the name. What is there is from a supervisor that is gone.
    match std::fs::remove_file(&socket) {
        Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
        _ => {}
    }
    let listener = UnixListener::bind(&socket)?;
    std::fs::set_permissions(&socket, std::fs::Permissions::from_mode(0o600))?;
    let accepting = sup.clone();
    std::thread::spawn(move || {
        static NEXT_CONN: AtomicU64 = AtomicU64::new(1);
        for stream in listener.incoming() {
            if accepting.is_over() {
                return;
            }
            match stream {
                Ok(s) => {
                    let sup = accepting.clone();
                    let conn_id = NEXT_CONN.fetch_add(1, SeqCst);
                    // Counted here, so that the supervisor cannot find itself idle before the thread runs.
                    sup.client_came();
                    std::thread::spawn(move || {
                        let desktop = client(&sup, s, conn_id);
                        sup.client_left_conn(desktop, conn_id);
                    });
                }
                // Out of descriptors, most likely. Not a reason to spin.
                Err(_) => std::thread::sleep(Duration::from_millis(100)),
            }
        }
    });
    sup.wait_end();
    // Wake the thread above, so that it lets go of the listener, and take the name away.
    let _ = UnixStream::connect(&socket);
    let _ = std::fs::remove_file(&socket);
    Ok(())
}

/// The caller is this user. The folder says so already, and this holds where a folder's mode does not.
fn same_user(s: &UnixStream) -> bool {
    #[cfg(target_os = "linux")]
    let uid = nix::sys::socket::getsockopt(s, nix::sys::socket::sockopt::PeerCredentials).map(|c| c.uid());
    #[cfg(not(target_os = "linux"))]
    let uid = nix::unistd::getpeereid(s).map(|(u, _)| u.as_raw());
    uid == Ok(nix::unistd::geteuid().as_raw())
}

#[derive(Deserialize)]
struct Request {
    #[serde(default)]
    schema: Option<String>,
    #[serde(default)]
    id: Option<String>,
    op: String,
    #[serde(default)]
    params: Value,
}

/// Set when the stream it belongs to is over, for whatever still writes to it.
struct Gone(Arc<AtomicBool>);

impl Drop for Gone {
    fn drop(&mut self) {
        self.0.store(true, SeqCst);
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PaneUse {
    busy: std::collections::BTreeMap<String, Vec<String>>,
}

/// Serve one connection. Returns whether the app was on it and did not say that it quits.
pub(crate) fn client(sup: &Arc<Supervisor>, stream: UnixStream, conn_id: u64) -> bool {
    let mut desktop = false;
    if !same_user(&stream) {
        return false;
    }
    if stream.set_write_timeout(Some(Duration::from_secs(5))).is_err() {
        return false;
    }
    let Ok(writer) = stream.try_clone() else { return false };
    let writer = Arc::new(Mutex::new(writer));
    let mut streams = Streams::default();
    let mut reader = BufReader::new(stream);
    let mut line = Vec::new();
    loop {
        line.clear();
        match reader.by_ref().take(LINE_MAX as u64).read_until(b'\n', &mut line) {
            Ok(n) if n > 0 && line.ends_with(b"\n") => {}
            // The end, or a line nobody sends. What follows could not be told from its rest.
            _ => {
                if desktop {
                    sup.window_activity(conn_id, Default::default());
                }
                return desktop;
            }
        }
        let request: Request = match serde_json::from_slice(&line) {
            Ok(r) => r,
            Err(e) => {
                send(&writer, None, &Err(ApiError::new(Code::InvalidRequest, format!("not a request: {e}"))));
                continue;
            }
        };
        let id = request.id;
        if request.schema.as_deref() != Some(SCHEMA) {
            let e = ApiError::new(Code::ProtocolMismatch, format!("this supervisor speaks {SCHEMA}")).with("protocol", PROTOCOL);
            send(&writer, id.as_deref(), &Err(e));
            continue;
        }
        match request.op.as_str() {
            "desktop.hello" => {
                let r = params::<Nothing>(request.params).map(|_| {
                    if !desktop {
                        sup.desktop_came();
                    }
                    desktop = true;
                    json!({})
                });
                send(&writer, id.as_deref(), &r);
            }
            "pane.use" if desktop && request.params.get("busy").is_some_and(Value::is_object) => {
                let r = params::<PaneUse>(request.params).map(|p| {
                    sup.window_activity(conn_id, p.busy);
                    json!({})
                });
                send(&writer, id.as_deref(), &r);
            }
            "desktop.quit" if desktop => {
                let r = params::<Nothing>(request.params).map(|_| {
                    desktop = false;
                    sup.window_activity(conn_id, Default::default());
                    json!({"operations": sup.desktop_quit()})
                });
                send(&writer, id.as_deref(), &r);
            }
            "stream.end" => {
                let r = params::<EndStream>(request.params).map(|p| {
                    streams.end(&p.stream);
                    json!({})
                });
                send(&writer, id.as_deref(), &r);
            }
            // These can take long. An answer carries its request's id, so the others need not wait for it.
            "watch" | "instance.logs" => {
                let (sup, writer, gone) = (sup.clone(), writer.clone(), streams.begin(id.as_deref()));
                let request_guard = sup.request_started();
                std::thread::spawn(move || {
                    let _pending = request_guard;
                    let mut out = Stream { writer, gone, id, seq: 0 };
                    let r =
                        if request.op == "watch" { watch(&sup, request.params, &mut out) } else { logs(&sup, request.params, &mut out) };
                    if let Err(e) = r {
                        send(&out.writer, out.id.as_deref(), &Err(e));
                    }
                });
            }
            // It can take minutes, and is ended when its client goes away.
            "fit.check" | "profile.options" | "fit.preview" => {
                let (sup, writer, gone) = (sup.clone(), writer.clone(), streams.begin(id.as_deref()));
                let request_guard = sup.request_started();
                std::thread::spawn(move || {
                    let _pending = request_guard;
                    let cancelled = || gone.load(SeqCst);
                    let r = if request.op == "profile.options" {
                        params(request.params).and_then(|ask| sup.profile_options_until(ask, &cancelled))
                    } else if request.op == "fit.preview" {
                        params(request.params).and_then(|ask| sup.fit_preview_until(&ask, &cancelled))
                    } else {
                        fit_check(&sup, request.params, &cancelled)
                    };
                    send(&writer, id.as_deref(), &r);
                });
            }
            op if can_take_long(op) => {
                let (sup, writer) = (sup.clone(), writer.clone());
                let request_guard = sup.request_started();
                std::thread::spawn(move || {
                    let _pending = request_guard;
                    let result = answer_to(&sup, &request.op, request.params, by(desktop), conn_id);
                    let over = request.op == "supervisor.shutdown" && result.is_ok();
                    if !over {
                        return send(&writer, id.as_deref(), &result);
                    }
                    // Whoever asked may have stopped reading. It is over all the same.
                    let (tx, rx) = std::sync::mpsc::channel();
                    std::thread::spawn(move || {
                        send(&writer, id.as_deref(), &result);
                        let _ = tx.send(());
                    });
                    let _ = rx.recv_timeout(Duration::from_secs(2));
                    sup.end();
                });
            }
            op => send(&writer, id.as_deref(), &answer_to(sup, op, request.params, by(desktop), conn_id)),
        }
    }
}

fn can_take_long(op: &str) -> bool {
    matches!(
        op,
        "operation.get"
            | "endpoint.add"
            | "profile.import"
            | "supervisor.shutdown"
            | "inventory.list"
            | "model.choices"
            | "instance.resume"
            | "telemetry.get"
    ) || op.starts_with("version.")
}

/// Who asks, by the connection: the app said so on its own.
fn by(desktop: bool) -> StartedBy {
    if desktop { StartedBy::Desktop } else { StartedBy::Cli }
}

/// What takes no parameter refuses them all.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Nothing {}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EndStream {
    /// The id of the request that began it.
    stream: String,
}

/// The streams of one connection, by the request that began each. All end with the connection.
#[derive(Default)]
struct Streams {
    all: HashMap<String, Gone>,
    unnamed: Vec<Gone>,
}

impl Streams {
    fn begin(&mut self, id: Option<&str>) -> Arc<AtomicBool> {
        let gone = Arc::<AtomicBool>::default();
        // Those that ended by themselves are let go of here.
        self.unnamed.retain(|g| Arc::strong_count(&g.0) > 1);
        self.all.retain(|_, g| Arc::strong_count(&g.0) > 1);
        match id {
            Some(id) => drop(self.all.insert(id.into(), Gone(gone.clone()))),
            None => self.unnamed.push(Gone(gone.clone())),
        }
        gone
    }
    fn end(&mut self, id: &str) {
        self.all.remove(id);
    }
}

fn send(writer: &Mutex<UnixStream>, id: Option<&str>, result: &Result<Value, ApiError>) {
    let _ = write(writer, &answer(id, result));
}

fn write(writer: &Mutex<UnixStream>, v: &Value) -> io::Result<()> {
    let mut stream = writer.lock().unwrap_or_else(|e| e.into_inner());
    stream.write_all(format!("{v}\n").as_bytes()).inspect_err(|_| {
        // A partial frame can never be followed by another reply.
        let _ = stream.shutdown(std::net::Shutdown::Both);
    })
}

/// One answer, and then events until the connection ends.
struct Stream {
    writer: Arc<Mutex<UnixStream>>,
    gone: Arc<AtomicBool>,
    id: Option<String>,
    seq: u64,
}

impl Stream {
    /// False when nobody is there any more.
    fn event(&mut self, name: &str, data: Value) -> bool {
        self.seq += 1;
        write(&self.writer, &event(self.id.as_deref(), name, self.seq, data)).is_ok()
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Watch {
    topics: Option<Vec<Topic>>,
}

fn watch(sup: &Arc<Supervisor>, v: Value, out: &mut Stream) -> Result<(), ApiError> {
    let topics = params::<Watch>(v)?.topics.unwrap_or(vec![Topic::Instance, Topic::Operation, Topic::Endpoint, Topic::Role]);
    let gone = out.gone.clone();
    sup.watch(&topics, &|| !gone.load(SeqCst), &mut |told| match told {
        Told::First(status) => write(&out.writer, &answer(out.id.as_deref(), &Ok(status))).is_ok(),
        Told::Changed(topic, v) => out.event(json!(topic).as_str().unwrap_or_default(), v),
        Told::Removed(topic, id) => out.event("removed", json!({"object": topic, "id": id})),
    })
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Logs {
    instance_id: String,
    lines: Option<usize>,
    #[serde(default)]
    follow: bool,
}

fn logs(sup: &Arc<Supervisor>, v: Value, out: &mut Stream) -> Result<(), ApiError> {
    let p: Logs = params(v)?;
    let (id, mut cursor, first) = sup.log(&p.instance_id, p.lines.unwrap_or(100).min(LOG_LINES_MAX))?;
    let first = json!({"instance_id": id, "run": first.run, "lines": first.lines, "more": first.more});
    let mut there = write(&out.writer, &answer(out.id.as_deref(), &Ok(first))).is_ok();
    while p.follow && there && !out.gone.load(SeqCst) && !sup.is_over() {
        match cursor.news() {
            Ok(Some(l)) => there = out.event("log", json!({"instance_id": id, "run": l.run, "lines": l.lines})),
            Ok(None) if !sup.has_instance(&id) => {
                out.event("removed", json!({"object": Topic::Instance, "id": id}));
                return Ok(());
            }
            // A disk that fails for a moment ends no log view. It is asked again.
            Ok(None) | Err(_) => std::thread::sleep(sup.limits.log_poll),
        }
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(rename_all = "snake_case")]
enum When {
    Idle,
    Now,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Start {
    name: String,
    profile: Option<String>,
    port: Option<u16>,
    /// `primary`: the start is for Primary, and serves the local override while it is there.
    #[serde(default)]
    role: Option<crate::roles::Role>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Stop {
    instance_id: String,
    when: Option<When>,
    drain_timeout_s: Option<u32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct PauseInstance {
    instance_id: String,
    when: Option<When>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ResumeInstance {
    instance_id: String,
    #[serde(default)]
    force: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Remove {
    instance_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GetOperation {
    operation_id: String,
    #[serde(default)]
    wait: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CancelOperation {
    operation_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Version {
    version: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct CheckVersion {
    max_age_s: Option<u32>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct AddEndpoint {
    url: String,
    name: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct RemoveEndpoint {
    endpoint_id: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Shutdown {
    #[serde(default)]
    stop_instances: bool,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct InventoryList {
    #[serde(default)]
    digests: bool,
}

/// A fit of a profile. Its settings are the profile's own, so none goes with it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct FitCheck {
    profile_id: String,
}

/// A pull is held to what its accepted fit read: the revision always, and the files when they are given.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ModelPull {
    model: String,
    revision: String,
    #[serde(default)]
    files: Option<Vec<String>>,
}

/// `fit.check` asks of a profile (`profile_id`) or of a model on the Hub (`model` and its settings), never both.
fn fit_check(sup: &Arc<Supervisor>, v: Value, cancel: &dyn Fn() -> bool) -> Result<Value, ApiError> {
    if v.get("profile_id").is_some() {
        return sup.fit_check_until(&params::<FitCheck>(v)?.profile_id, cancel);
    }
    sup.fit_model(&params::<crate::fit::Ask>(v)?, cancel)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TelemetryGet {
    instance_id: Option<String>,
    endpoint_id: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct TurnOrEventList {
    instance_id: Option<String>,
    endpoint_id: Option<String>,
    limit: Option<usize>,
}

/// A parameter nobody knows is refused. Left out in silence, a newer client's word could change what happens:
/// a `host` that is not read would start a Runner here that was meant for another machine.
fn params<T: serde::de::DeserializeOwned>(v: Value) -> Result<T, ApiError> {
    let v = if v.is_null() { json!({}) } else { v };
    serde_json::from_value(v).map_err(|e| ApiError::new(Code::InvalidRequest, e.to_string()))
}

/// `by` is who asks: the app or a command line.
fn answer_to(sup: &Arc<Supervisor>, op: &str, v: Value, by: StartedBy, conn_id: u64) -> Result<Value, ApiError> {
    match op {
        "status" => params::<Nothing>(v).and_then(|_| sup.status()),
        "profile.import" => params::<Nothing>(v).and_then(|_| sup.import_previous()),
        "role.resolve" => sup.resolve_role(params(v)?, by),
        // Before the other role.* requests: it is no edit of the roles, and returns an operation.
        "role.switch" => {
            if v.get("endpoint_id").is_some_and(|e| !e.is_null()) {
                return Err(ApiError::new(Code::InvalidRequest, "a switch starts a profile; role set attaches a server"));
            }
            let mut v = v;
            if let Some(o) = v.as_object_mut() {
                o.remove("endpoint_id");
            }
            Ok(json!(sup.role_switch(params(v)?, by)?))
        }
        op if op.starts_with("role.") => sup.role_request(params(json!({"op":op,"params":v}))?),
        op if op.starts_with("profile.") => sup.profile_request(params(json!({"op":op,"params":v}))?),
        "inventory.list" => sup.inventory_list(params::<InventoryList>(v)?.digests),
        "model.choices" => params::<Nothing>(v).and_then(|_| sup.model_choices()),
        "telemetry.get" => {
            let p: TelemetryGet = params(v)?;
            sup.telemetry_get(p.instance_id.as_deref(), p.endpoint_id.as_deref())
        }
        "pane.use" => sup.pane_use(conn_id, params(v)?).map(|_| json!({})),
        "pane.release" => {
            let p: crate::telemetry::PaneReleaseParams = params(v)?;
            sup.pane_release(conn_id, &p.pane_id).map(|_| json!({}))
        }
        "turn.report" => sup.turn_report(params(v)?).map(|_| json!({})),
        "turn.list" => {
            let p: TurnOrEventList = params(v)?;
            sup.turn_list(p.instance_id.as_deref(), p.endpoint_id.as_deref(), p.limit)
        }
        "event.list" => {
            let p: TurnOrEventList = params(v)?;
            sup.event_list(p.instance_id.as_deref(), p.endpoint_id.as_deref(), p.limit)
        }
        "instance.list" => {
            params::<Nothing>(v)?;
            Ok(json!({"instances": sup.instances()?}))
        }
        // The owner turns the local override off or on: a rename that never writes over a file.
        "override.off" | "override.on" => params::<Nothing>(v).and_then(|_| sup.local_toggle(op == "override.on")),
        "instance.start" => {
            let p: Start = params(v)?;
            Ok(json!(sup.start_as(&p.name, p.profile.as_deref(), p.port, p.role, by)?))
        }
        "instance.stop" | "instance.restart" => {
            let p: Stop = params(v)?;
            let kind = if op == "instance.stop" { Kind::Stop } else { Kind::Restart };
            let drain = p.drain_timeout_s.map(|s| Duration::from_secs(s.into()));
            let now = matches!(p.when, Some(When::Now));
            Ok(json!(sup.stop_for(kind, &p.instance_id, now, drain, by)?))
        }
        "instance.pause" => {
            let p: PauseInstance = params(v)?;
            Ok(json!(sup.pause(&p.instance_id, matches!(p.when, Some(When::Now)))?))
        }
        "instance.resume" => {
            let p: ResumeInstance = params(v)?;
            Ok(json!(sup.resume_with(&p.instance_id, p.force, by)?))
        }
        "instance.remove" => sup.remove(&params::<Remove>(v)?.instance_id).map(|_| json!({})),
        "operation.get" => {
            let p: GetOperation = params(v)?;
            Ok(json!(sup.operation(&p.operation_id, p.wait)?))
        }
        "operation.cancel" => Ok(json!(sup.cancel(&params::<CancelOperation>(v)?.operation_id)?)),
        "version.list" => {
            params::<Nothing>(v)?;
            Ok(sup.versions())
        }
        "version.check" => {
            let p: CheckVersion = params(v)?;
            // Once a day is enough for a tab that is opened often. Who asks in words asks for now.
            sup.version_check(Duration::from_secs(p.max_age_s.unwrap_or(86_400).into()))
        }
        "model.pull" => {
            let p: ModelPull = params(v)?;
            Ok(json!(sup.pull(&p.model, &p.revision, p.files)?))
        }
        "version.install" | "version.select" => {
            let p: Version = params(v)?;
            if op == "version.install" { Ok(json!(sup.install(&p.version)?)) } else { sup.version_select(&p.version) }
        }
        "endpoint.add" => {
            let p: AddEndpoint = params(v)?;
            Ok(json!(sup.endpoint_add(&p.url, p.name.as_deref())?))
        }
        "endpoint.remove" => sup.endpoint_remove(&params::<RemoveEndpoint>(v)?.endpoint_id).map(|_| json!({})),
        "supervisor.shutdown" => sup.shutdown(params::<Shutdown>(v)?.stop_instances).map(|_| json!({})),
        "desktop.quit" => Err(ApiError::new(Code::InvalidRequest, "desktop.quit comes after desktop.hello on the same connection")),
        _ => Err(ApiError::new(Code::InvalidRequest, format!("no operation {op:?} in this version"))),
    }
}

#[test]
fn past_anonymous_streams_do_not_accumulate() {
    let mut streams = Streams::default();
    let live = streams.begin(None);
    for _ in 0..50 {
        drop(streams.begin(None));
    }
    assert_eq!(streams.unnamed.len(), 2);
    assert!(!live.load(std::sync::atomic::Ordering::Relaxed));
}
