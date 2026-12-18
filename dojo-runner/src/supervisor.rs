//! The one authority over the Runners it started on this machine.
//!
//! All state is behind one lock, and `changed` wakes whoever waits for a part of it. Each operation has a
//! thread of its own, and so has each process: its keeper polls `/health`, collects the exit, and is the only
//! one that does. A child is signalled only under the lock and only while it has not been collected, so its
//! pid cannot have passed to another process.
use crate::contract::*;
use crate::limits::Limits;
use crate::logs::{Cursor, Events, Lines, Output};
use crate::probe::{self, Capabilities, Health, ProbeError, Resident};
use crate::process::{self, Ended, Held, Seen};
use crate::profile::{Profile, plain_name};
use crate::releases::{self, Source};
use crate::setup::{self, Env, Paths};
use nix::sys::signal::Signal;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::{BTreeMap, VecDeque};
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream, UdpSocket};
use std::ops::{Index, IndexMut};
use std::path::PathBuf;
use std::process::{Child, Command};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// One sample of GPU and host memory before or after a stop.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct MemoryReading {
    pub gpu_used_bytes: Option<u64>,
    pub process_gpu_bytes: Option<u64>,
    pub other_gpu_processes: Vec<String>,
    pub process_rss_bytes: Option<u64>,
    pub process_footprint_bytes: Option<u64>,
    pub ram_available_bytes: Option<u64>,
}

impl MemoryReading {
    /// Parse recorded `nvidia-smi` CSV outputs (`--query-gpu=memory.used` and
    /// `--query-compute-apps=pid,process_name,used_gpu_memory`, in MiB without units).
    pub fn from_nvidia_smi(gpu_csv: &str, apps_csv: Option<&str>, pid: Option<u32>) -> Self {
        let mut gpu_total = 0u64;
        let mut saw_gpu = false;
        for line in gpu_csv.lines().map(str::trim).filter(|l| !l.is_empty()) {
            let Ok(mib) = line.parse::<u64>() else {
                saw_gpu = false;
                break;
            };
            gpu_total = gpu_total.saturating_add(mib.saturating_mul(1024 * 1024));
            saw_gpu = true;
        }
        let mut proc_gpu = None;
        let mut others = Vec::new();
        if saw_gpu && let Some(apps) = apps_csv {
            let mut my_bytes = 0u64;
            let mut saw_apps_ok = true;
            for line in apps.lines().map(str::trim).filter(|l| !l.is_empty()) {
                let mut parts = line.split(',').map(str::trim);
                let (Some(p_s), Some(name), Some(m_s)) = (parts.next(), parts.next(), parts.next()) else {
                    saw_apps_ok = false;
                    break;
                };
                let (Ok(app_pid), Ok(mib)) = (p_s.parse::<u32>(), m_s.parse::<u64>()) else {
                    saw_apps_ok = false;
                    break;
                };
                if Some(app_pid) == pid {
                    my_bytes = my_bytes.saturating_add(mib.saturating_mul(1024 * 1024));
                } else if mib > 0 {
                    let base = std::path::Path::new(name).file_name().and_then(|n| n.to_str()).unwrap_or(name);
                    others.push(format!("{base} (pid {app_pid})"));
                }
            }
            if saw_apps_ok && pid.is_some() {
                proc_gpu = Some(my_bytes);
            }
        }
        Self { gpu_used_bytes: saw_gpu.then_some(gpu_total), process_gpu_bytes: proc_gpu, other_gpu_processes: others, ..Self::default() }
    }
}

/// How GPU and system memory are read before and after a stop.
#[derive(Clone)]
pub struct MemoryProbe(Arc<dyn Fn(Option<u32>) -> MemoryReading + Send + Sync>);

impl std::fmt::Debug for MemoryProbe {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("MemoryProbe(..)")
    }
}

impl Default for MemoryProbe {
    fn default() -> Self {
        Self::none()
    }
}

impl MemoryProbe {
    pub fn none() -> Self {
        Self(Arc::new(|_| MemoryReading::default()))
    }
    pub fn from_fn(f: impl Fn(Option<u32>) -> MemoryReading + Send + Sync + 'static) -> Self {
        Self(Arc::new(f))
    }
    pub fn real() -> Self {
        Self::from_fn(read_real_memory)
    }
    pub fn read(&self, pid: Option<u32>) -> MemoryReading {
        (self.0)(pid)
    }
}

fn read_real_memory(pid: Option<u32>) -> MemoryReading {
    let mut r = MemoryReading::default();
    #[cfg(target_os = "linux")]
    {
        if let Ok(meminfo) = std::fs::read_to_string("/proc/meminfo") {
            for line in meminfo.lines() {
                if let Some(rest) = line.strip_prefix("MemAvailable:")
                    && let Some(kb) = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok())
                {
                    r.ram_available_bytes = Some(kb.saturating_mul(1024));
                    break;
                }
            }
        }
        if let Some(p) = pid
            && let Ok(status) = std::fs::read_to_string(format!("/proc/{p}/status"))
        {
            for line in status.lines() {
                if let Some(rest) = line.strip_prefix("VmRSS:")
                    && let Some(kb) = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok())
                {
                    r.process_rss_bytes = Some(kb.saturating_mul(1024));
                    break;
                }
            }
        }
    }
    let smi = std::path::Path::new("/usr/bin/nvidia-smi");
    if smi.is_file() {
        let query = |flag: &str| {
            let mut c = Command::new(smi);
            c.args([flag, "--format=csv,noheader,nounits"]).env_clear().env("PATH", "/usr/bin:/bin");
            process::output_within(c, Duration::from_secs(2))
                .ok()
                .filter(|(e, _)| e.code == Some(0))
                .and_then(|(_, b)| String::from_utf8(b).ok())
        };
        if let Some(gpu_csv) = query("--query-gpu=memory.used") {
            let apps_csv = query("--query-compute-apps=pid,process_name,used_gpu_memory");
            let gpu = MemoryReading::from_nvidia_smi(&gpu_csv, apps_csv.as_deref(), pid);
            r.gpu_used_bytes = gpu.gpu_used_bytes;
            r.process_gpu_bytes = gpu.process_gpu_bytes;
            r.other_gpu_processes = gpu.other_gpu_processes;
        }
    }
    r
}

/// What a supervisor uses that is not its own. Tests put stand-ins here.
#[derive(Debug, Clone)]
pub struct Outside {
    /// Where Runners come from.
    pub runner: Source,
    /// The environment it was started in. The login shell begins with this, and with nothing else.
    pub around: Env,
    /// How GPU and system memory are read before and after a stop.
    pub memory: MemoryProbe,
}

impl Outside {
    pub fn real() -> Self {
        // The socket tests run this binary in a guarded test home. They must use
        // the same stand-in as the in-process tests, even on a machine with a GPU.
        let memory = if std::env::var_os("DOJO_RUNNER_TEST").is_some() { MemoryProbe::none() } else { MemoryProbe::real() };
        Self { runner: Source::shipped(), around: std::env::vars_os().collect(), memory }
    }
}

pub struct Supervisor {
    state: Mutex<St>,
    changed: Condvar,
    pub limits: Limits,
    paths: Paths,
    /// `dojo-runner` itself, which the login shell runs to print its environment.
    program: PathBuf,
    outside: Outside,
    env: OnceLock<Env>,
    events: Events,
    info: SupervisorInfo,
    /// Stands in front of every id, so that none comes back after this process is gone.
    epoch: String,
    /// How many more times the records can be written.
    #[cfg(test)]
    saves_left: Mutex<u32>,
    /// No end of a process is seen, as of one that the system cannot end.
    #[cfg(test)]
    blind: std::sync::atomic::AtomicBool,
}

#[derive(Default)]
struct St {
    roles: crate::roles::Stored,
    // Window connection -> stable instance id -> pane names in running turns.
    activity: BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    instances: Instances,
    endpoints: Vec<Endpoint>,
    operations: VecDeque<Op>,
    ids: u64,
    clients: usize,
    /// The app, while it is here or may come back.
    desktop: Option<Desktop>,
    idle_since: Option<Instant>,
    /// No new work is taken.
    closing: bool,
    over: bool,
}

#[derive(Default)]
struct Desktop {
    connections: usize,
    /// Since when there is none, and nobody said that it quits.
    gone: Option<Instant>,
}

/// The instances in the order they came. A number is never given again, so a thread that holds one can only
/// mean its own instance.
#[derive(Default)]
struct Instances {
    all: BTreeMap<usize, Inst>,
    next: usize,
}

impl Instances {
    fn add(&mut self, i: Inst) -> usize {
        self.next += 1;
        self.all.insert(self.next, i);
        self.next
    }
    fn iter(&self) -> impl Iterator<Item = &Inst> {
        self.all.values()
    }
    fn named(&self, name: &str) -> Option<usize> {
        self.all.iter().find(|(_, i)| i.p.name == name).map(|(at, _)| *at)
    }
}

impl Index<usize> for Instances {
    type Output = Inst;
    fn index(&self, at: usize) -> &Inst {
        &self.all[&at]
    }
}

impl IndexMut<usize> for Instances {
    fn index_mut(&mut self, at: usize) -> &mut Inst {
        self.all.get_mut(&at).expect("an instance is removed only when nothing works on it")
    }
}

/// A port that is this supervisor's to give, from before the start until the process is gone.
///
/// Runner binds its port only after the load (gap G3), and until then nothing shows that it is taken. The
/// supervisor of another user on the same machine would choose the same one. So whoever gives a port binds
/// the UDP port of the same number first. Runner does not use it, only one process can have it, every user
/// meets it, and the system lets go of it however the supervisor ends.
struct Port {
    number: u16,
    claim: Option<UdpSocket>,
}

impl Drop for Port {
    fn drop(&mut self) {
        // A field is dropped after this, so the socket is closed here, with no child to take a copy along.
        let _none = process::no_child_starts();
        self.claim = None;
    }
}

impl Port {
    /// This port and no other. Its claim may have been given back a moment ago, while a child was starting. The
    /// child has a copy of it for a few milliseconds more: the system lets the parent go on before it closes
    /// what the child does not keep. Seen up to 6 ms on busy cores.
    fn claim_this(number: u16) -> Option<Self> {
        let until = Instant::now() + Duration::from_millis(100);
        loop {
            let port = Self::claim(number);
            if port.is_some() || Instant::now() >= until {
                return port;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    /// None when somebody has the claim, or a server the port itself.
    fn claim(number: u16) -> Option<Self> {
        let _none = process::no_child_starts();
        let claim = UdpSocket::bind((Ipv4Addr::LOCALHOST, number)).ok()?;
        // Not made before it is sure: one that is let go of takes the lock that is held here.
        if looks_free(number) { Some(Self { number, claim: Some(claim) }) } else { None }
    }
}

struct Op {
    p: Operation,
    now: bool,
    cancel: bool,
    /// Its effect is there to see, and only its own end is still to be written down. Whoever acts on what
    /// they saw must not be told that the instance is busy, so a new request waits for that moment.
    settled: bool,
    /// A person asked for it. Only a person takes that back.
    asked: Option<Wait>,
    /// The app is gone that had started the instance. At the end of this wait it is stopped, and does not serve
    /// on: nobody would come back for it. An app that returns takes this back, and nothing else.
    lost: Option<Wait>,
    bound_profile: Option<Profile>,
}

/// How long a turn that runs is waited for, and since when.
#[derive(Clone, Copy)]
struct Wait {
    since: Instant,
    limit: Duration,
}

impl Wait {
    /// Time in the queue does not count.
    fn over(&self, began: Instant) -> bool {
        self.since.max(began).elapsed() >= self.limit
    }
}

struct Inst {
    p: Instance,
    fixed_port: Option<u16>,
    /// Held through a restart, so that the new process gets the old one's.
    port: Option<Port>,
    profile: Option<Profile>,
    child: Option<Child>,
    /// The process has ended, and its last lines are still being read.
    collecting: bool,
    /// A process of an earlier supervisor that did not end with it.
    orphan: Option<Held>,
    output: Option<Arc<Output>>,
    stop_asked: bool,
    sigkilled: bool,
    /// SIGKILL did not end it. Nobody waits for it any more.
    stuck: bool,
    /// Why the supervisor itself ended a process that was starting.
    refused: Option<ApiError>,
    /// When the newest health answer was asked for.
    fresh: Option<Instant>,
    last_poll: Option<Instant>,
    missed: u32,
    /// Serving, unloaded or loading: what it goes back to when a drain is given up.
    active: State,
    load_generation: Option<u64>,
    ended: Option<Ended>,
    arguments: Vec<String>,
    environment_names: Vec<String>,
    process_start: Option<String>,
    last_rss_bytes: Option<u64>,
    last_footprint_bytes: Option<u64>,
    busy_panes: Vec<String>,
    resume_port: Option<u16>,
}

/// One instance in `managed.json`. Environment variables by name only: HF_TOKEN is one of them.
#[derive(Debug, Serialize, Deserialize)]
struct Record {
    instance_id: String,
    name: String,
    profile: Option<String>,
    started_by: StartedBy,
    #[serde(default)]
    owner_change: Option<OwnerChange>,
    state: State,
    fixed_port: Option<u16>,
    port: Option<u16>,
    pid: Option<u32>,
    process_start: Option<String>,
    binary: Option<String>,
    /// What the file had passed when this process was started from it.
    #[serde(default)]
    binary_checks: Vec<Check>,
    runner_version: Option<String>,
    arguments: Vec<String>,
    environment_names: Vec<String>,
    failure: Option<Failure>,
    #[serde(default)]
    pause: Option<Pause>,
}

#[derive(Debug, Serialize, Deserialize)]
struct Records {
    schema: String,
    instances: Vec<Record>,
    endpoints: Vec<(String, String, String)>,
}

/// Why it is listed as failed, and why nothing but a stop is taken for it.
const ORPHAN: &str = "it still runs, though the supervisor that started it is gone. It can be used and stopped. It can be started \
                      or restarted after that: this supervisor did not start it, so it hears neither its end nor its output";

const RECORDS_SCHEMA: &str = "dojo.runner.managed.v1";

impl Inst {
    fn new(id: String, name: &str, by: StartedBy) -> Self {
        Self {
            p: Instance {
                instance_id: id,
                name: name.into(),
                origin: "managed".into(),
                started_by: by,
                owner_change: None,
                state: State::Stopped,
                state_since: now(),
                profile: None,
                pid: None,
                port: None,
                started_at: None,
                url_here: None,
                runner_version: None,
                binary: None,
                binary_checks: vec![],
                restart_needed: vec![],
                warnings: vec![],
                resident_model: None,
                context: None,
                slots: None,
                active_requests: None,
                failure: None,
                operation_id: None,
                pause: None,
            },
            fixed_port: None,
            port: None,
            profile: None,
            child: None,
            collecting: false,
            orphan: None,
            output: None,
            stop_asked: false,
            sigkilled: false,
            stuck: false,
            refused: None,
            fresh: None,
            last_poll: None,
            missed: 0,
            active: State::Serving,
            load_generation: None,
            ended: None,
            arguments: vec![],
            environment_names: vec![],
            process_start: None,
            last_rss_bytes: None,
            last_footprint_bytes: None,
            busy_panes: vec![],
            resume_port: None,
        }
    }

    fn belongs_to(&mut self, by: StartedBy) {
        (self.p.started_by, self.p.owner_change) = (by, None);
    }

    /// A person took back the stop of a server whose app is gone. Nobody else is left to whom it could belong.
    fn kept_by_a_person(&mut self) {
        let from = self.p.started_by;
        self.belongs_to(StartedBy::Cli);
        let reason = "the app that started it is gone, and somebody cancelled the stop that followed. No app's end stops it now".into();
        self.p.owner_change = Some(OwnerChange { from, at: now(), reason });
    }

    fn is_the_apps(&self) -> bool {
        self.p.started_by == StartedBy::Desktop
    }

    fn running(&self) -> bool {
        self.child.is_some() || self.collecting || self.orphan.is_some()
    }

    /// Signal the process. False when there is none any more. A child's number is its own for as long as it is
    /// not collected, and that happens under the lock that the caller holds.
    fn signal(&self, s: Signal) -> Result<bool, String> {
        match (&self.child, &self.orphan) {
            (Some(c), _) => process::send(c.id(), s),
            (None, Some(o)) => o.signal(s),
            _ => Ok(false),
        }
    }

    /// Nothing is known of a server that does not run.
    fn forget_process(&mut self) {
        let p = &mut self.p;
        (p.pid, p.port, p.url_here) = (None, None, None);
        (p.resident_model, p.context, p.slots, p.active_requests) = (None, None, None, None);
        (p.started_at, p.warnings) = (None, vec![]);
        self.process_start = None;
        (self.last_rss_bytes, self.last_footprint_bytes) = (None, None);
    }
}

impl St {
    fn op(&mut self, id: &str) -> Option<&mut Op> {
        self.operations.iter_mut().find(|o| o.p.operation_id == id)
    }
    fn current_op(&mut self, at: usize) -> Option<&mut Op> {
        let id = self.instances.all.get(&at)?.p.operation_id.clone()?;
        self.op(&id)
    }
    fn phase(&mut self, op: &str, phase: Phase) {
        if let Some(o) = self.op(op) {
            o.p.phase = phase;
        }
    }
    /// What an app starts ends with it. So the app has to be known before anything is its own: a request that
    /// was on its way when it quit comes too late.
    fn may_own(&self, by: StartedBy) -> Result<(), ApiError> {
        if by == StartedBy::Desktop && self.desktop.is_none() {
            return Err(ApiError::new(Code::Cancelled, "the app that asked for it has quit"));
        }
        Ok(())
    }
    fn cancelled(&mut self, op: &str) -> bool {
        self.op(op).is_some_and(|o| o.cancel)
    }
    /// This operation does nothing more. It says so of itself only: another one may have taken its place, and
    /// that one has yet to begin.
    fn settle(&mut self, op: &str) {
        if let Some(o) = self.op(op) {
            o.settled = true;
        }
    }
    fn at_work(&self) -> bool {
        self.instances.iter().any(|i| i.running() && !i.stuck) || self.operations.iter().any(|o| !o.p.phase.over())
    }
    fn find(&self, who: &str) -> Result<usize, ApiError> {
        let by = |is: &dyn Fn(&Inst) -> bool| self.instances.all.iter().find(|(_, i)| is(i)).map(|(at, _)| *at);
        if let Some(at) = by(&|i| i.p.instance_id == who).or_else(|| by(&|i| i.p.name == who)) {
            return Ok(at);
        }
        if self.endpoints.iter().any(|e| e.endpoint_id == who || e.name == who) {
            return Err(ApiError::new(Code::NotManaged, format!("{who} was not started by Dojo, so Dojo does not stop or restart it")));
        }
        Err(ApiError::new(Code::NotFound, format!("no instance {who}")))
    }
    fn open(&self) -> Result<(), ApiError> {
        if self.closing {
            return Err(ApiError::new(Code::Busy, "the supervisor is shutting down").retryable());
        }
        Ok(())
    }
}

/// What `watch` tells of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Topic {
    Role,
    Endpoint,
    Instance,
    Operation,
}

/// Nothing to tell of. That a server was looked at again is no news, and it would come every five seconds.
fn same(a: &Value, b: &Value) -> bool {
    let (Value::Object(a), Value::Object(b)) = (a, b) else { return a == b };
    a.len() == b.len() && a.iter().all(|(k, v)| k == "checked_at" || b.get(k) == Some(v))
}

pub enum Told {
    First(Value),
    Changed(Topic, Value),
    Removed(Topic, String),
}

fn alternate_name(profile: &str, suffix: u64) -> String {
    // A non-hex digit keeps e.g. i-abc from producing another reserved id on every try.
    let end = format!("-r{suffix}");
    format!("{}{end}", &profile[..profile.len().min(64 - end.len())])
}

/// A name that somebody gives. One that looks like an id is nobody's: a stop of the one would reach the other.
fn check_name(name: &str) -> Result<(), ApiError> {
    if !plain_name(name) {
        return Err(ApiError::new(Code::InvalidRequest, "a name has letters, digits, '-', '_' and '.', at most 64"));
    }
    let parts: Vec<_> = name.split('-').collect();
    if let ["i" | "op" | "h" | "e", epoch, n] = parts[..]
        && [epoch, n].iter().all(|p| !p.is_empty() && p.bytes().all(|b| b.is_ascii_hexdigit()))
    {
        return Err(ApiError::new(Code::InvalidRequest, format!("{name} has the form of an id. Take another name")));
    }
    Ok(())
}

/// What ended a server that was asked to stop. Nothing is known of the end of one that is not a child.
fn ended_by(ended: Option<Ended>, killed: bool) -> EndedBy {
    match ended {
        // A kill that came as it ended by itself ended nothing.
        Some(Ended { signal: Some(9), .. }) | None if killed => EndedBy::Sigkill,
        Some(Ended { code: Some(143), .. }) => EndedBy::RunnerLimit,
        _ => EndedBy::Itself,
    }
}

/// What a look at a child says. An error in looking is no end: that is one only when the process is gone too.
fn what_became(looked: std::io::Result<Option<std::process::ExitStatus>>, there: impl FnOnce() -> bool) -> Option<Ended> {
    match looked {
        Ok(status) => status.map(Ended::from),
        Err(_) if there() => None,
        Err(_) => Some(Ended { code: None, signal: None }),
    }
}

fn cancelled() -> ApiError {
    ApiError::new(Code::Cancelled, "it was cancelled")
}

fn paused_error(name: &str, pause: &Pause, what: &str) -> ApiError {
    ApiError::new(Code::InstancePaused, format!("{name} is paused since {}. Use resume before {what}", pause.since))
        .with("since", pause.since.clone())
}

fn format_gib(bytes: u64) -> String {
    format!("{:.1} GiB", bytes as f64 / (1024.0 * 1024.0 * 1024.0))
}

fn judge_release(before: &MemoryReading, after: &MemoryReading) -> Release {
    let measured_at = now();
    if let (Some(b_gpu), Some(a_gpu), Some(held)) = (before.gpu_used_bytes, after.gpu_used_bytes, before.process_gpu_bytes)
        && held > 0
    {
        let dropped = b_gpu.saturating_sub(a_gpu);
        let (result, message) = if u128::from(dropped) * 5 >= u128::from(held) * 4 {
            (ReleaseResult::Confirmed, format!("{} of GPU memory released", format_gib(dropped)))
        } else {
            let others =
                if after.other_gpu_processes.is_empty() { String::new() } else { format!(" ({})", after.other_gpu_processes.join(", ")) };
            (ReleaseResult::NotConfirmed, format!("Runner has stopped, but the card still shows {} in use{others}", format_gib(a_gpu)))
        };
        return Release {
            result,
            measured_at,
            gpu_used_before_bytes: Some(b_gpu),
            gpu_used_after_bytes: Some(a_gpu),
            process_gpu_bytes: Some(held),
            process_rss_bytes: before.process_rss_bytes,
            process_footprint_bytes: before.process_footprint_bytes,
            ram_available_before_bytes: before.ram_available_bytes,
            ram_available_after_bytes: after.ram_available_bytes,
            released_bytes: Some(dropped),
            message,
        };
    }
    if before.gpu_used_bytes.is_none()
        && let (Some(fp), Some(b_ram), Some(a_ram)) =
            (before.process_footprint_bytes, before.ram_available_bytes, after.ram_available_bytes)
        && fp > 0
    {
        let gained = a_ram.saturating_sub(b_ram);
        let (result, message) = if u128::from(gained) * 5 >= u128::from(fp) * 4 {
            (ReleaseResult::Confirmed, format!("{} of unified memory released", format_gib(gained)))
        } else {
            (ReleaseResult::NotConfirmed, format!("Runner has stopped, and available memory rose by {}", format_gib(gained)))
        };
        return Release {
            result,
            measured_at,
            gpu_used_before_bytes: None,
            gpu_used_after_bytes: None,
            process_gpu_bytes: None,
            process_rss_bytes: before.process_rss_bytes,
            process_footprint_bytes: Some(fp),
            ram_available_before_bytes: Some(b_ram),
            ram_available_after_bytes: Some(a_ram),
            released_bytes: Some(gained),
            message,
        };
    }
    Release {
        result: ReleaseResult::ProcessGone,
        measured_at,
        gpu_used_before_bytes: before.gpu_used_bytes,
        gpu_used_after_bytes: after.gpu_used_bytes,
        process_gpu_bytes: before.process_gpu_bytes,
        process_rss_bytes: before.process_rss_bytes,
        process_footprint_bytes: before.process_footprint_bytes,
        ram_available_before_bytes: before.ram_available_bytes,
        ram_available_after_bytes: after.ram_available_bytes,
        released_bytes: None,
        message: "Runner has stopped. The GPU memory could not be measured".into(),
    }
}

/// Nothing has the port. Binding alone does not say so on macOS, where a server on all addresses and one on
/// 127.0.0.1 can share a port; connecting alone does not see a program that holds it and does not listen.
fn port_free(port: u16) -> bool {
    let _none = process::no_child_starts();
    looks_free(port)
}

fn looks_free(port: u16) -> bool {
    let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
    TcpListener::bind(addr).is_ok() && TcpStream::connect_timeout(&addr, Duration::from_millis(200)).is_err()
}

fn port_taken(port: u16, by: Option<probe::Identity>) -> ApiError {
    let who = match &by {
        Some(i) => match (&i.server, i.pid) {
            (Some(s), Some(pid)) => format!("a {s} that Dojo does not manage (pid {pid})"),
            (Some(s), None) => format!("a server of {s}"),
            _ => "a server that is no Runner".into(),
        },
        None => "another program".into(),
    };
    ApiError::new(Code::PortInUse, format!("port {port} is taken by {who}")).retryable().with("port", port)
}

impl Supervisor {
    /// Takes over the records of the supervisor before this one. The caller holds the lock file.
    pub fn new(paths: Paths, program: PathBuf, limits: Limits, outside: Outside) -> Arc<Self> {
        let warnings = setup::network_home(&paths.runner).map(|_| "home_on_network".to_string()).into_iter().collect();
        let started = SystemTime::now();
        let millis = started.duration_since(UNIX_EPOCH).unwrap_or_default().as_millis();
        let me = Arc::new(Self {
            state: Mutex::new(St { roles: crate::roles::Stored::load(&paths), ..St::default() }),
            changed: Condvar::new(),
            events: Events::new(paths.logs().join("events.jsonl"), limits.log_cap),
            limits,
            paths,
            program,
            outside,
            env: OnceLock::new(),
            info: SupervisorInfo {
                version: env!("CARGO_PKG_VERSION").into(),
                pid: std::process::id(),
                started_at: rfc3339(started),
                protocol: PROTOCOL,
                warnings,
            },
            epoch: format!("{millis:x}"),
            #[cfg(test)]
            saves_left: Mutex::new(u32::MAX),
            #[cfg(test)]
            blind: Default::default(),
        });
        releases::clean(&me.paths);
        me.take_over();
        let (a, b) = (me.clone(), me.clone());
        std::thread::spawn(move || a.housekeeping());
        std::thread::spawn(move || b.watch_endpoints());
        me
    }

    fn lock(&self) -> MutexGuard<'_, St> {
        self.state.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn wait<'a>(&self, g: MutexGuard<'a, St>, at_most: Duration) -> MutexGuard<'a, St> {
        self.changed.wait_timeout(g, at_most).unwrap_or_else(|e| e.into_inner()).0
    }

    fn id(&self, st: &mut St, kind: &str) -> String {
        st.ids += 1;
        format!("{kind}-{}-{}", self.epoch, st.ids)
    }

    fn set_state(&self, i: &mut Inst, s: State) {
        if i.p.state != s {
            i.p.state = s;
            i.p.state_since = now();
            self.events.write(
                "instance",
                json!({"instance_id": i.p.instance_id, "name": i.p.name, "state": s, "pid": i.p.pid, "port": i.p.port,
                       "failure": i.p.failure.as_ref().map(|f| json!({"code": f.code, "message": f.message}))}),
            );
        }
    }

    // ------------------------------------------------------------------ records

    fn save(&self, st: &St) -> std::io::Result<()> {
        #[cfg(test)]
        {
            let mut left = self.saves_left.lock().unwrap();
            *left = left.checked_sub(1).ok_or_else(|| std::io::Error::other("the disk of this test is full"))?;
        }
        let records = Records {
            schema: RECORDS_SCHEMA.into(),
            instances: st
                .instances
                .iter()
                .map(|i| Record {
                    instance_id: i.p.instance_id.clone(),
                    name: i.p.name.clone(),
                    profile: i.p.profile.clone(),
                    started_by: i.p.started_by,
                    owner_change: i.p.owner_change.clone(),
                    state: i.p.state,
                    fixed_port: i.fixed_port,
                    port: i.p.port,
                    pid: i.p.pid,
                    process_start: i.process_start.clone(),
                    binary: i.p.binary.clone(),
                    binary_checks: i.p.binary_checks.clone(),
                    runner_version: i.p.runner_version.clone(),
                    arguments: i.arguments.clone(),
                    environment_names: i.environment_names.clone(),
                    failure: i.p.failure.clone(),
                    pause: i.p.pause.clone(),
                })
                .collect(),
            endpoints: st.endpoints.iter().map(|e| (e.endpoint_id.clone(), e.name.clone(), e.url.clone())).collect(),
        };
        setup::write_private(&self.paths.managed(), &serde_json::to_string_pretty(&records)?)
    }

    /// Save after a change that must not fail for it: a full disk stops no server.
    fn save_or_say(&self, st: &St) {
        if let Err(e) = self.save(st) {
            self.events.write("record_not_written", json!({"error": e.to_string()}));
        }
    }

    fn take_over(&self) {
        let path = self.paths.managed();
        let Ok(text) = std::fs::read_to_string(&path) else { return };
        let records = match serde_json::from_str::<Records>(&text) {
            Ok(r) if r.schema == RECORDS_SCHEMA => r,
            _ => {
                // It may be the only trace of something. It is put aside and not written over.
                let _ = std::fs::rename(&path, path.with_extension("unreadable"));
                self.events.write("record_unreadable", json!({}));
                return;
            }
        };
        let mut st = self.lock();
        let until = Instant::now() + self.limits.orphan_wait;
        for r in records.instances {
            let mut i = Inst::new(r.instance_id, &r.name, r.started_by);
            i.p.profile = r.profile;
            i.p.runner_version = r.runner_version;
            i.p.binary = r.binary.clone();
            i.p.binary_checks = r.binary_checks;
            i.p.owner_change = r.owner_change;
            i.fixed_port = r.fixed_port;
            i.arguments = r.arguments;
            i.environment_names = r.environment_names;
            i.p.failure = r.failure;
            i.p.pause = r.pause;
            i.p.state = State::Stopped;
            if let Some(pid) = r.pid {
                let was = Held::new(pid, r.process_start.clone(), r.binary.unwrap_or_default().into());
                while was.seen() != Seen::Gone && Instant::now() < until {
                    std::thread::sleep(Duration::from_millis(50));
                }
                let (code, message) = match was.seen() {
                    Seen::Gone => (Code::SupervisorEnded, "its supervisor ended, and it ended with it".into()),
                    Seen::It => (Code::Orphan, ORPHAN.into()),
                    // It may be there. This is the only trace of it, so it stays.
                    Seen::Unknown(why) => (Code::Orphan, format!("{ORPHAN}. Or it may have ended, which cannot be found out: {why}")),
                };
                i.p.failure = Some(Failure { code, message, exit_code: None, signal: None, log_tail: vec![] });
                if code == Code::Orphan {
                    (i.p.pid, i.p.port, i.process_start) = (Some(pid), r.port, r.process_start);
                    i.orphan = Some(was);
                    i.p.state = State::Failed;
                    // Its app is not here yet. If it does not come, what it started ends, as after any loss.
                    if i.is_the_apps() {
                        st.desktop = Some(Desktop { connections: 0, gone: Some(Instant::now()) });
                    }
                }
            } else if r.state == State::Failed {
                i.p.state = State::Failed;
            }
            st.instances.add(i);
        }
        for (endpoint_id, name, url) in records.endpoints {
            st.endpoints.push(blank_endpoint(endpoint_id, name, url));
        }
        self.save_or_say(&st);
    }

    // --------------------------------------------------------------- operations

    fn when_settled<'a>(&self, mut st: MutexGuard<'a, St>, at: usize) -> MutexGuard<'a, St> {
        while st.current_op(at).is_some_and(|o| o.settled && !o.p.phase.over()) {
            st = self.wait(st, Duration::from_secs(1));
        }
        st
    }

    /// Make `at`'s next operation and run `work` on a thread of its own, after `before` is over.
    fn begin(
        self: &Arc<Self>,
        st: &mut St,
        at: usize,
        kind: Kind,
        now_: bool,
        before: Option<String>,
        work: impl FnOnce(&Arc<Self>, &str) -> Result<Option<EndedBy>, ApiError> + Send + 'static,
    ) -> Operation {
        let target = st.instances[at].p.instance_id.clone();
        let p = self.enlist(st, kind, target, now_);
        let id = p.operation_id.clone();
        st.instances[at].p.operation_id = Some(id.clone());
        let me = self.clone();
        std::thread::spawn(move || {
            if let Some(before) = before {
                let mut st = me.lock();
                while st.op(&before).is_some_and(|o| !o.p.phase.over()) {
                    st = me.wait(st, Duration::from_secs(1));
                }
            }
            let result = work(&me, &id);
            let mut st = me.lock();
            let i = &mut st.instances[at];
            if !i.running() {
                i.port = None;
            }
            if i.p.operation_id.as_ref() == Some(&id) {
                i.p.operation_id = None;
            }
            me.close(&mut st, &id, result);
        });
        self.changed.notify_all();
        p
    }

    fn enlist(&self, st: &mut St, kind: Kind, target: String, now_: bool) -> Operation {
        let p = Operation {
            operation_id: self.id(st, "op"),
            kind,
            target,
            phase: Phase::Queued,
            started_at: now(),
            progress: None,
            error: None,
            ended_by: None,
            waiting_for: vec![],
        };
        st.operations.push_back(Op {
            p: p.clone(),
            now: now_,
            cancel: false,
            settled: false,
            asked: None,
            lost: None,
            bound_profile: None,
        });
        let over = st.operations.iter().filter(|o| o.p.phase.over()).count();
        for _ in self.limits.operations_kept..over {
            if let Some(old) = st.operations.iter().position(|o| o.p.phase.over()) {
                st.operations.remove(old);
            }
        }
        p
    }

    fn close(&self, st: &mut St, id: &str, result: Result<Option<EndedBy>, ApiError>) {
        if let Some(o) = st.op(id) {
            match result {
                Ok(ended_by) => (o.p.phase, o.p.ended_by) = (Phase::Done, ended_by),
                Err(e) => {
                    o.p.phase = if e.code == Code::Cancelled { Phase::Cancelled } else { Phase::Failed };
                    o.p.error = Some(e);
                }
            }
            self.events.write("operation", json!(o.p));
        }
        self.changed.notify_all();
    }

    /// Take an operation back. One that is over is given as it is: it was quicker than the request. What was
    /// done already is not undone, so a restart that is cancelled after its stop leaves the instance stopped.
    /// Whoever takes back the stop of a lost app's server keeps that server: it is as if they had started it.
    pub fn cancel(&self, id: &str) -> Result<Operation, ApiError> {
        let mut st = self.lock();
        let Some(o) = st.op(id) else {
            return Err(ApiError::new(Code::NotFound, format!("no operation {id}")));
        };
        if !o.p.phase.over() && !o.settled {
            if o.p.kind == Kind::Stop && o.p.phase != Phase::Draining {
                return Err(ApiError::new(Code::Busy, "a stop can be taken back only while it waits for the running turns"));
            }
            if o.p.kind == Kind::Pause && !matches!(o.p.phase, Phase::Queued | Phase::Waiting | Phase::Draining) {
                return Err(ApiError::new(Code::Busy, "a pause can be taken back only before the server is stopped"));
            }
            o.cancel = true;
            o.p.waiting_for.clear();
            let (kind, target, lost, p) = (o.p.kind, o.p.target.clone(), o.lost.take().is_some(), o.p.clone());
            if kind == Kind::Pause
                && let Some(at) = st.instances.all.iter().find(|(_, i)| i.p.instance_id == target).map(|(at, _)| *at)
            {
                self.undo_pause_locked(&mut st, at);
            } else if lost && let Some(i) = st.instances.all.values_mut().find(|i| i.p.instance_id == target) {
                i.kept_by_a_person();
                self.save_or_say(&st);
            }
            self.changed.notify_all();
            return Ok(p);
        }
        Ok(o.p.clone())
    }

    fn undo_pause_locked(&self, st: &mut St, at: usize) {
        let i = &mut st.instances[at];
        i.p.pause = None;
        if i.orphan.is_none() && i.p.state == State::Draining {
            let back = i.active;
            self.set_state(i, back);
        }
        self.save_or_say(st);
    }

    /// `by` says who asks for it. What the app starts ends with the app.
    pub fn start(self: &Arc<Self>, name: &str, profile: Option<&str>, port: Option<u16>, by: StartedBy) -> Result<Operation, ApiError> {
        check_name(name)?;
        if port == Some(0) {
            return Err(ApiError::new(Code::InvalidRequest, "port 0 is no port"));
        }
        let mut st = self.lock();
        st.open()?;
        if st.endpoints.iter().any(|e| e.name == name) {
            return Err(ApiError::new(Code::InvalidRequest, format!("{name} is the name of an attached server")));
        }
        if let Some(at) = st.instances.named(name) {
            st = self.when_settled(st, at);
            st.open()?;
        }
        self.start_locked(&mut st, name, profile, port, by)
    }

    fn start_locked(
        self: &Arc<Self>,
        st: &mut St,
        name: &str,
        profile: Option<&str>,
        port: Option<u16>,
        by: StartedBy,
    ) -> Result<Operation, ApiError> {
        let at = st.instances.named(name);
        let profile = match (profile, at.and_then(|at| st.instances[at].p.profile.clone())) {
            (Some(p), _) => p.to_string(),
            (None, Some(p)) => p,
            (None, None) => return Err(ApiError::new(Code::InvalidRequest, format!("{name} is new and needs a profile"))),
        };
        Profile::load(&self.paths.profiles(), &profile)?;
        if let Some(at) = at {
            if let Some(pz) = &st.instances[at].p.pause {
                return Err(paused_error(name, pz, "starting it"));
            }
            let i = &st.instances[at];
            let same = i.p.profile.as_deref() == Some(&profile) && port.is_none_or(|p| i.fixed_port == Some(p) || i.p.port == Some(p));
            let running = i.running();
            if let Some(op) = st.current_op(at) {
                if op.p.kind == Kind::Start && !op.cancel && same {
                    return Ok(op.p.clone());
                }
                let id = op.p.operation_id.clone();
                return Err(ApiError::new(Code::Busy, format!("another operation runs on {name}")).retryable().with("operation_id", id));
            }
            if st.instances[at].stuck && running {
                let m = format!("the last process of {name} could not be ended, and is there still. Stop {name} before it starts again");
                return Err(ApiError::new(Code::Busy, m));
            }
            if running && same && st.instances[at].orphan.is_none() {
                // It is as asked already. The answer is an operation that is done, as for any other start.
                let op = self.begin(st, at, Kind::Start, false, None, |_, _| Ok(None));
                st.settle(&op.operation_id);
                return Ok(op);
            }
            if running {
                return Err(ApiError::new(Code::Busy, format!("{name} runs already. Stop it before it starts another way")));
            }
        }
        st.may_own(by)?;
        let at = at.unwrap_or_else(|| {
            let id = self.id(st, "i");
            st.instances.add(Inst::new(id, name, by))
        });
        let i = &mut st.instances[at];
        i.p.profile = Some(profile);
        i.belongs_to(by);
        i.fixed_port = port.or(i.fixed_port);
        Ok(self.begin(st, at, Kind::Start, false, None, move |me, op| me.do_start(at, op).map(|_| None)))
    }

    /// `stop` and `restart`. A stop overtakes whatever runs on the instance: one that waited its turn behind
    /// a start would wait for the whole load.
    pub fn stop(self: &Arc<Self>, kind: Kind, who: &str, now_: bool, drain: Option<Duration>) -> Result<Operation, ApiError> {
        self.stop_for(kind, who, now_, drain, StartedBy::Cli)
    }

    /// `by` as for a start, which the restart of an instance that does not run is. One that runs
    /// keeps whose it is.
    pub fn stop_for(
        self: &Arc<Self>,
        kind: Kind,
        who: &str,
        now_: bool,
        drain: Option<Duration>,
        by: StartedBy,
    ) -> Result<Operation, ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        st = self.when_settled(st, at);
        st.open()?;
        let at = st.find(who)?;
        if kind == Kind::Restart
            && let Some(pz) = &st.instances[at].p.pause
        {
            return Err(paused_error(&st.instances[at].p.name, pz, "restarting it"));
        }
        let brings_back = kind == Kind::Restart && !st.instances[at].running() && st.current_op(at).is_none();
        if brings_back {
            st.may_own(by)?;
        }
        let op = self.stop_at(&mut st, at, kind, now_, drain, false)?;
        if brings_back {
            st.instances[at].belongs_to(by);
        }
        Ok(op)
    }

    /// A person asks, or an app is `lost`. Both can want the same stop, in either order. Each has its own wait
    /// in it, and a turn may run until the later one is over.
    fn stop_at(
        self: &Arc<Self>,
        st: &mut St,
        at: usize,
        kind: Kind,
        now_: bool,
        drain: Option<Duration>,
        lost: bool,
    ) -> Result<Operation, ApiError> {
        let wait = Wait { since: Instant::now(), limit: drain.unwrap_or(self.limits.drain_timeout_default) };
        // The same can be told twice, by a connection that ended in between. The first time counts.
        let wants = |op: &mut Op| if lost { op.lost = op.lost.or(Some(wait)) } else { op.asked = op.asked.or(Some(wait)) };
        let mut before = None;
        if let Some(op) = st.current_op(at) {
            // One that has settled does nothing more, whatever is asked of it. This comes after it.
            if op.p.kind == kind && !op.cancel && !op.settled {
                op.now |= now_;
                wants(op);
                let p = op.p.clone();
                self.changed.notify_all();
                return Ok(p);
            }
            let id = op.p.operation_id.clone();
            if kind != Kind::Stop && !op.settled {
                return Err(ApiError::new(Code::Busy, "another operation runs on it").retryable().with("operation_id", id));
            }
            op.cancel |= !op.settled;
            before = Some(id);
        }
        if kind == Kind::Restart && st.instances[at].orphan.is_some() {
            return Err(ApiError::new(Code::Orphan, ORPHAN));
        }
        let p = self.begin(st, at, kind, now_, before, move |me, op| {
            let ended_by = me.do_stop(at, op)?;
            if kind == Kind::Restart {
                me.do_start(at, op)?;
            }
            Ok(Some(ended_by))
        });
        if let Some(op) = st.op(&p.operation_id) {
            wants(op);
        }
        Ok(p)
    }

    /// Drain active work, stop the managed server, measure the memory release, and hold the instance paused until Resume.
    pub fn pause(self: &Arc<Self>, who: &str, now_: bool) -> Result<Operation, ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        st = self.when_settled(st, at);
        st.open()?;
        let at = st.find(who)?;
        if let Some(op) = st.current_op(at) {
            if op.p.kind == Kind::Pause && !op.cancel && !op.settled {
                op.now |= now_;
                let p = op.p.clone();
                self.changed.notify_all();
                return Ok(p);
            }
            if !op.settled {
                let id = op.p.operation_id.clone();
                return Err(ApiError::new(Code::Busy, "another operation runs on it").retryable().with("operation_id", id));
            }
        }
        if st.instances[at].p.pause.is_some() && !st.instances[at].running() {
            let op = self.begin(&mut st, at, Kind::Pause, now_, None, |_, _| Ok(Some(EndedBy::AlreadyStopped)));
            st.settle(&op.operation_id);
            return Ok(op);
        }
        let remembered_port = st.instances[at]
            .p
            .port
            .or_else(|| st.instances[at].port.as_ref().map(|p| p.number))
            .or(st.instances[at].fixed_port)
            .or_else(|| st.instances[at].p.pause.as_ref().and_then(|pz| pz.port));
        let prev_pause = st.instances[at].p.pause.clone();
        if !st.instances[at].running() {
            let ts = now();
            st.instances[at].p.pause = Some(Pause {
                since: ts.clone(),
                method: PauseMethod::Stop,
                port: remembered_port,
                release: Some(Release {
                    result: ReleaseResult::ProcessGone,
                    measured_at: ts,
                    gpu_used_before_bytes: None,
                    gpu_used_after_bytes: None,
                    process_gpu_bytes: None,
                    process_rss_bytes: None,
                    process_footprint_bytes: None,
                    ram_available_before_bytes: None,
                    ram_available_after_bytes: None,
                    released_bytes: None,
                    message: "Nothing to release".into(),
                }),
            });
            if let Err(e) = self.save(&st) {
                st.instances[at].p.pause = prev_pause;
                return Err(ApiError::internal("managed.json", e));
            }
            let op = self.begin(&mut st, at, Kind::Pause, now_, None, |_, _| Ok(Some(EndedBy::AlreadyStopped)));
            st.settle(&op.operation_id);
            return Ok(op);
        }
        st.instances[at].p.pause = Some(Pause { since: now(), method: PauseMethod::Stop, port: remembered_port, release: None });
        if let Err(e) = self.save(&st) {
            st.instances[at].p.pause = prev_pause;
            return Err(ApiError::internal("managed.json", e));
        }
        Ok(self.begin(&mut st, at, Kind::Pause, now_, None, move |me, op| me.do_pause(at, op).map(Some)))
    }

    /// End a pause by checking fit when applicable and starting the instance with its profile on the same port
    /// when free, or another managed port when taken.
    pub fn resume(self: &Arc<Self>, who: &str, by: StartedBy) -> Result<Operation, ApiError> {
        self.resume_with(who, false, by)
    }

    /// End a pause, optionally overriding a confirmed insufficient-memory fit refusal when `force` is set.
    /// Binds the pre-resume check to the original `instance_id` and exact `Profile` value all the way through `launch`.
    pub fn resume_with(self: &Arc<Self>, who: &str, force: bool, by: StartedBy) -> Result<Operation, ApiError> {
        let (original_at, instance_id, instance_name, checked_profile, running) = {
            let mut st = self.lock();
            st.open()?;
            let at = st.find(who)?;
            st = self.when_settled(st, at);
            st.open()?;
            let at = st.find(who)?;
            let profile_id = st.instances[at]
                .p
                .profile
                .clone()
                .ok_or_else(|| ApiError::new(Code::InvalidRequest, format!("{} has no profile", st.instances[at].p.name)))?;
            let profile = Profile::load(&self.paths.profiles(), &profile_id)?;
            if let Some(op) = st.current_op(at) {
                if op.p.kind == Kind::Resume && !op.cancel && !op.settled && op.bound_profile.as_ref() == Some(&profile) {
                    return Ok(op.p.clone());
                }
                if !op.settled {
                    let id = op.p.operation_id.clone();
                    return Err(ApiError::new(Code::Busy, "another operation runs on it").retryable().with("operation_id", id));
                }
            }
            if st.instances[at].p.pause.is_none() {
                if st.instances[at].running() && st.instances[at].orphan.is_none() {
                    let op = self.begin(&mut st, at, Kind::Resume, false, None, |_, _| Ok(None));
                    st.settle(&op.operation_id);
                    return Ok(op);
                }
                return Err(ApiError::new(
                    Code::InvalidRequest,
                    format!("{} is not paused. Use start to start it", st.instances[at].p.name),
                ));
            }
            if st.instances[at].stuck && st.instances[at].running() {
                let m = format!(
                    "the last process of {} could not be ended, and is there still. Stop {} before it starts again",
                    st.instances[at].p.name, st.instances[at].p.name
                );
                return Err(ApiError::new(Code::Busy, m));
            }
            if st.instances[at].p.started_by == StartedBy::Desktop && by == StartedBy::Desktop {
                st.may_own(StartedBy::Desktop)?;
            }
            let running: Vec<String> = st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect();
            (at, st.instances[at].p.instance_id.clone(), st.instances[at].p.name.clone(), profile, running)
        };

        if !force {
            match crate::fit::check_profile(&self.paths, self.env(), &self.limits, &checked_profile, running) {
                Ok(fit_view) => {
                    let answer = fit_view["answer"].as_str().unwrap_or("unknown").to_string();
                    self.events.write(
                        "resume_fit",
                        json!({"instance_id": &instance_id, "profile": &checked_profile.profile_id, "answer": &answer, "forced": false}),
                    );
                    if let Some(why) = crate::fit::confirmed_insufficient_memory(&fit_view) {
                        return Err(ApiError::new(
                            Code::DoesNotFit,
                            format!("cannot resume {instance_name}: {why}. Use resume --force to resume anyway"),
                        )
                        .with("instance_id", instance_id)
                        .with("profile", checked_profile.profile_id)
                        .with("answer", answer)
                        .with("fit", fit_view));
                    }
                }
                Err(e) => {
                    self.events.write(
                        "resume_fit",
                        json!({"instance_id": &instance_id, "profile": &checked_profile.profile_id, "answer": "absent", "reason": e.message, "forced": false}),
                    );
                }
            }
        } else {
            self.events.write(
                "resume_fit",
                json!({"instance_id": &instance_id, "profile": &checked_profile.profile_id, "answer": "skipped", "forced": true}),
            );
        }

        let mut st = self.lock();
        st.open()?;
        if !st.instances.all.get(&original_at).is_some_and(|i| i.p.instance_id == instance_id) {
            return Err(ApiError::new(Code::NotFound, format!("no instance {instance_id}")));
        }
        st = self.when_settled(st, original_at);
        st.open()?;
        if !st.instances.all.get(&original_at).is_some_and(|i| i.p.instance_id == instance_id) {
            return Err(ApiError::new(Code::NotFound, format!("no instance {instance_id}")));
        }
        let at = original_at;
        let current_profile_id = st.instances[at]
            .p
            .profile
            .clone()
            .ok_or_else(|| ApiError::new(Code::InvalidRequest, format!("{} has no profile", st.instances[at].p.name)))?;
        let current_profile = Profile::load(&self.paths.profiles(), &current_profile_id)?;
        if current_profile_id != checked_profile.profile_id || current_profile != checked_profile {
            return Err(ApiError::new(
                Code::ProfileConflict,
                format!("profile {} changed while checking fit; ask resume again", checked_profile.profile_id),
            )
            .retryable()
            .with("instance_id", instance_id)
            .with("profile", checked_profile.profile_id));
        }
        if let Some(op) = st.current_op(at) {
            if op.p.kind == Kind::Resume && !op.cancel && !op.settled && op.bound_profile.as_ref() == Some(&checked_profile) {
                return Ok(op.p.clone());
            }
            if !op.settled {
                let id = op.p.operation_id.clone();
                return Err(ApiError::new(Code::Busy, "another operation runs on it").retryable().with("operation_id", id));
            }
        }
        if st.instances[at].p.pause.is_none() {
            if st.instances[at].running() && st.instances[at].orphan.is_none() {
                let op = self.begin(&mut st, at, Kind::Resume, false, None, |_, _| Ok(None));
                st.settle(&op.operation_id);
                return Ok(op);
            }
            return Err(ApiError::new(Code::InvalidRequest, format!("{} is not paused. Use start to start it", st.instances[at].p.name)));
        }
        if st.instances[at].stuck && st.instances[at].running() {
            let m = format!(
                "the last process of {} could not be ended, and is there still. Stop {} before it starts again",
                st.instances[at].p.name, st.instances[at].p.name
            );
            return Err(ApiError::new(Code::Busy, m));
        }
        if st.instances[at].p.started_by == StartedBy::Desktop {
            if by == StartedBy::Desktop {
                st.may_own(StartedBy::Desktop)?;
                st.instances[at].belongs_to(StartedBy::Desktop);
            } else if st.desktop.is_none() {
                st.instances[at].belongs_to(StartedBy::Cli);
            }
        }
        st.instances[at].resume_port = st.instances[at].p.pause.as_ref().and_then(|pz| pz.port);
        let bound_for_op = checked_profile.clone();
        let bound = (instance_id, checked_profile);
        let op = self.begin(&mut st, at, Kind::Resume, false, None, move |me, op| {
            let r = me.do_start_checked(at, op, Some(bound));
            let mut st = me.lock();
            st.instances[at].resume_port = None;
            if r.is_ok() && st.instances[at].p.pause.is_some() {
                st.instances[at].p.pause = None;
                me.save_or_say(&st);
                me.changed.notify_all();
            }
            r.map(|_| None)
        });
        if let Some(o) = st.op(&op.operation_id) {
            o.bound_profile = Some(bound_for_op);
        }
        Ok(op)
    }

    /// One complete snapshot for this connection. An empty snapshot also releases
    /// its holds on disconnect, without clearing activity in another window.
    pub(crate) fn window_activity(&self, window: u64, mut busy: BTreeMap<String, Vec<String>>) {
        let mut st = self.lock();
        busy.retain(|id, names| !names.is_empty() && st.instances.iter().any(|i| i.p.instance_id == *id));
        if busy.is_empty() {
            if st.activity.remove(&window).is_none() {
                return;
            }
        } else {
            st.activity.insert(window, busy);
        }
        let St { instances, activity, .. } = &mut *st;
        for i in instances.all.values_mut() {
            i.busy_panes = activity.values().filter_map(|panes| panes.get(&i.p.instance_id)).flatten().cloned().collect();
            i.busy_panes.sort();
        }
        self.changed.notify_all();
    }

    /// Record the names of panes that are currently busy on `who`, so a pause waits for them between requests.
    pub fn set_busy_panes(&self, who: &str, panes: Vec<String>) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        st.instances[at].busy_panes = panes;
        self.changed.notify_all();
        Ok(())
    }

    fn pause_drain<'a>(&'a self, mut st: MutexGuard<'a, St>, at: usize, op: &str) -> Result<MutexGuard<'a, St>, ApiError> {
        let began = Instant::now();
        let orphan = st.instances[at].orphan.is_some();
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, st.instances[at].p.port.unwrap_or(0)));
        let pid = st.instances[at].p.pid;
        let (mut orphan_idle, mut silent) = (false, 0u32);
        let (mut quiet_polls, mut last_quiet_at, mut last_fresh) = (0u32, None::<Instant>, None::<Instant>);
        if !orphan {
            self.set_state(&mut st.instances[at], State::Draining);
        }
        let init_panes = st.instances[at].busy_panes.clone();
        if let Some(o) = st.op(op) {
            o.p.phase = if init_panes.is_empty() { Phase::Draining } else { Phase::Waiting };
            o.p.waiting_for = init_panes;
        }
        self.changed.notify_all();
        loop {
            if orphan {
                drop(st);
                let other = || probe::capabilities(addr, self.limits.health_timeout).is_ok_and(|c| c.pid.is_some() && c.pid != pid);
                match probe::health(addr, self.limits.health_timeout) {
                    Ok(_) if other() => silent += 1,
                    Ok(h) => (orphan_idle, silent) = (h.active_requests == Some(0), 0),
                    Err(_) => silent += 1,
                }
                st = self.lock();
            }
            if st.cancelled(op) {
                self.undo_pause_locked(&mut st, at);
                st.settle(op);
                self.changed.notify_all();
                return Err(cancelled());
            }
            if !st.instances[at].running() || (!orphan && st.instances[at].p.state != State::Draining) {
                if let Some(o) = st.op(op) {
                    o.p.waiting_for.clear();
                }
                return Ok(st);
            }
            let (now_flag, lost) = st.op(op).map_or((false, None), |o| (o.now, o.lost));
            if now_flag || lost.is_some_and(|w| w.over(began)) {
                if let Some(o) = st.op(op) {
                    o.p.waiting_for.clear();
                }
                return Ok(st);
            }
            let panes = st.instances[at].busy_panes.clone();
            if !panes.is_empty() {
                (quiet_polls, last_quiet_at) = (0, None);
                let mut changed_meta = false;
                if let Some(o) = st.op(op)
                    && (o.p.phase != Phase::Waiting || o.p.waiting_for != panes)
                {
                    o.p.phase = Phase::Waiting;
                    o.p.waiting_for = panes;
                    changed_meta = true;
                }
                if changed_meta {
                    self.changed.notify_all();
                }
                st = self.wait(st, Duration::from_millis(50));
                continue;
            }
            let unresponsive =
                (!orphan && st.instances[at].missed >= self.limits.missed_polls) || (orphan && silent >= self.limits.missed_polls);
            if unresponsive {
                if let Some(o) = st.op(op) {
                    o.p.waiting_for.clear();
                }
                return Ok(st);
            }
            let (active, fresh) = (st.instances[at].p.active_requests, st.instances[at].fresh);
            let mut want_waiting: Vec<String> = Vec::new();
            if active.is_some_and(|n| n > 0) || (orphan && !orphan_idle) {
                (quiet_polls, last_quiet_at) = (0, None);
                want_waiting.push("active_requests".into());
            } else if (orphan && orphan_idle) || (active == Some(0) && fresh.is_some_and(|t| t >= began)) {
                let ready = match last_quiet_at {
                    None => true,
                    Some(prev) => prev.elapsed() >= self.limits.yield_quiet_interval && (orphan || fresh > last_fresh),
                };
                if ready {
                    quiet_polls += 1;
                    last_quiet_at = Some(Instant::now());
                    last_fresh = fresh;
                    if quiet_polls >= self.limits.yield_quiet_polls.max(1) {
                        if let Some(o) = st.op(op) {
                            o.p.waiting_for.clear();
                        }
                        return Ok(st);
                    }
                }
            }
            let mut changed_meta = false;
            if let Some(o) = st.op(op)
                && (o.p.phase != Phase::Draining || o.p.waiting_for != want_waiting)
            {
                o.p.phase = Phase::Draining;
                o.p.waiting_for = want_waiting;
                changed_meta = true;
            }
            if changed_meta {
                self.changed.notify_all();
            }
            st = self.wait(st, Duration::from_millis(50));
        }
    }

    fn do_pause(&self, at: usize, op: &str) -> Result<EndedBy, ApiError> {
        let mut st = self.lock();
        if st.cancelled(op) {
            self.undo_pause_locked(&mut st, at);
            st.settle(op);
            self.changed.notify_all();
            return Err(cancelled());
        }
        if let Some(o) = st.instances[at].orphan.clone() {
            drop(st);
            let seen = o.seen();
            st = self.lock();
            if let Seen::Unknown(why) = seen {
                return Err(self.cannot_be_known(&mut st, at, op, &why));
            }
        }
        let should_drain = {
            let i = &st.instances[at];
            i.running() && i.p.state != State::Unloaded && (i.p.state.answers() || i.orphan.is_some()) && !st.op(op).is_some_and(|o| o.now)
        };
        if should_drain {
            st = self.pause_drain(st, at, op)?;
        }
        if st.cancelled(op) {
            self.undo_pause_locked(&mut st, at);
            st.settle(op);
            self.changed.notify_all();
            return Err(cancelled());
        }
        let still_running = st.instances[at].running();
        let pid = st.instances[at].p.pid;
        let health_rss = st.instances[at].last_rss_bytes;
        let health_fp = st.instances[at].last_footprint_bytes;
        if let Some(o) = st.op(op) {
            o.p.waiting_for.clear();
            o.p.phase = if still_running { Phase::Stopping } else { Phase::Measuring };
        }
        self.changed.notify_all();
        drop(st);

        let mut before = if still_running { self.outside.memory.read(pid) } else { MemoryReading::default() };
        before.process_rss_bytes = health_rss.or(before.process_rss_bytes);
        before.process_footprint_bytes = health_fp.or(before.process_footprint_bytes);

        let mut st = self.lock();
        let ended = if st.instances[at].running() {
            let e = self.bring_down(st, at, op, Signal::SIGTERM)?;
            st = self.lock();
            e
        } else {
            ended_by(st.instances[at].ended, st.instances[at].sigkilled)
        };
        st.phase(op, Phase::Measuring);
        self.changed.notify_all();
        drop(st);

        let measure_began = Instant::now();
        let mut prev_after: Option<MemoryReading> = None;
        let release = loop {
            let after = self.outside.memory.read(None);
            let rel = judge_release(&before, &after);
            let no_gpu_signal = before.gpu_used_bytes.is_none() && before.process_footprint_bytes.is_none();
            let steady = prev_after
                .as_ref()
                .is_some_and(|p| p.gpu_used_bytes == after.gpu_used_bytes && p.ram_available_bytes == after.ram_available_bytes);
            if rel.result == ReleaseResult::Confirmed
                || no_gpu_signal
                || steady
                || measure_began.elapsed() >= self.limits.release_measure_limit
            {
                break rel;
            }
            prev_after = Some(after);
            std::thread::sleep(self.limits.release_measure_poll);
        };

        let mut st = self.lock();
        if let Some(pz) = &mut st.instances[at].p.pause {
            pz.release = Some(release);
        }
        st.settle(op);
        self.save_or_say(&st);
        self.changed.notify_all();
        Ok(ended)
    }

    /// Take a stopped or failed instance off the list, with its logs: nothing would name them any more.
    pub fn remove(&self, who: &str) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        st = self.when_settled(st, at);
        st.open()?;
        let at = st.find(who)?;
        let i = &st.instances[at];
        if let Some(pz) = &i.p.pause {
            return Err(paused_error(&i.p.name, pz, "removing it"));
        }
        let given_up = i.orphan.is_some() && i.stuck;
        if i.running() && !given_up || i.p.operation_id.is_some() || !matches!(i.p.state, State::Stopped | State::Failed) {
            return Err(ApiError::new(Code::Busy, format!("{} is not stopped. Stop it before it is removed", i.p.name)));
        }
        let id = i.p.instance_id.clone();
        st.instances.all.remove(&at);
        self.save_or_say(&st);
        self.changed.notify_all();
        drop(st);
        self.events.write("instance_removed", json!({"instance_id": id}));
        match std::fs::remove_dir_all(self.paths.logs().join(&id)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(ApiError::internal("it is removed, and its logs are not", e)),
            _ => Ok(()),
        }
    }

    /// It is not signalled, since it may be another process. Whoever knows better can take it off the list.
    fn cannot_be_known(&self, st: &mut St, at: usize, op: &str, why: &str) -> ApiError {
        let i = &mut st.instances[at];
        i.stuck = true;
        let m = format!(
            "whether process {} is still {} cannot be found out: {why}. It is not signalled. End it yourself if it is, and then remove {} from the list",
            i.p.pid.unwrap_or(0),
            i.p.name,
            i.p.name
        );
        st.settle(op);
        self.changed.notify_all();
        ApiError::new(Code::Orphan, m)
    }

    /// Nobody is told when a process ends that is not a child, so it is looked for.
    fn look_for_orphans(&self) {
        let all: Vec<_> = {
            let st = self.lock();
            let quiet = st.instances.all.iter().filter(|(_, i)| i.p.operation_id.is_none());
            quiet.filter_map(|(at, i)| Some((*at, i.p.pid, i.orphan.clone()?))).collect()
        };
        for (at, pid, o) in all {
            if o.seen() != Seen::Gone {
                continue;
            }
            let mut st = self.lock();
            let Some(i) = st.instances.all.get_mut(&at) else { continue };
            if i.p.operation_id.is_some() || i.orphan.is_none() || i.p.pid != pid {
                continue;
            }
            i.orphan = None;
            i.forget_process();
            let message = "it outlived its supervisor, and has ended since".into();
            i.p.failure = Some(Failure { code: Code::SupervisorEnded, message, exit_code: None, signal: None, log_tail: vec![] });
            self.set_state(i, State::Stopped);
            self.save_or_say(&st);
            self.changed.notify_all();
        }
    }

    /// Wait until no turn runs. Ok when it may be stopped now.
    fn drain<'a>(self: &'a Arc<Self>, mut st: MutexGuard<'a, St>, at: usize, op: &str) -> Result<MutexGuard<'a, St>, ApiError> {
        let began = Instant::now();
        st.phase(op, Phase::Draining);
        let orphan = st.instances[at].orphan.is_some();
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, st.instances[at].p.port.unwrap_or(0)));
        let pid = st.instances[at].p.pid;
        let (mut orphan_idle, mut silent) = (false, 0);
        if !orphan {
            self.set_state(&mut st.instances[at], State::Draining);
        }
        self.changed.notify_all();
        loop {
            if orphan {
                // No keeper asks this one.
                drop(st);
                let other = || probe::capabilities(addr, self.limits.health_timeout).is_ok_and(|c| c.pid.is_some() && c.pid != pid);
                match probe::health(addr, self.limits.health_timeout) {
                    // It has lost its port, and what another server there has to do says nothing about it.
                    Ok(_) if other() => silent += 1,
                    Ok(h) => (orphan_idle, silent) = (h.active_requests == Some(0), 0),
                    Err(_) => silent += 1,
                }
                st = self.lock();
            }
            let i = &st.instances[at];
            if !orphan && i.p.state != State::Draining {
                return Err(ApiError::new(Code::Exited, "it ended by itself while it was waited for"));
            }
            // An answer from before the wait says nothing about now. One that does not answer has no turn that
            // anybody could wait for.
            let idle = i.p.active_requests == Some(0) && i.fresh.is_some_and(|t| t >= began);
            let idle = idle || orphan_idle || silent >= self.limits.missed_polls;
            // More than one of these can be true by the time this looks. What a person asked for comes
            // first: they were told that it is so. Then the last turn's end, and the limit at last.
            self.notice_desktop_loss(&mut st);
            let (now, asked, lost) = st.op(op).map_or((false, None, None), |o| (o.now, o.asked, o.lost));
            let late = [asked, lost].iter().flatten().all(|w| w.over(began));
            let e = if st.cancelled(op) {
                cancelled()
            } else if idle || now || late && lost.is_some() {
                return Ok(st);
            } else if late {
                let waited = asked.map_or(0, |w| w.limit.as_secs());
                let m = format!("it still had work after {waited} s, and goes on serving");
                ApiError::new(Code::DrainTimeout, m).retryable()
            } else {
                st = self.wait(st, Duration::from_millis(50));
                continue;
            };
            if !orphan {
                let i = &mut st.instances[at];
                let back = i.active;
                self.set_state(i, back);
            }
            st.settle(op);
            self.changed.notify_all();
            return Err(e);
        }
    }

    fn do_stop(self: &Arc<Self>, at: usize, op: &str) -> Result<EndedBy, ApiError> {
        let mut st = self.lock();
        if st.cancelled(op) {
            return Err(cancelled());
        }
        let i = &st.instances[at];
        if !i.running() {
            return Ok(EndedBy::AlreadyStopped);
        }
        // No turn is waited for at one that could not be stopped after it.
        if let Some(o) = i.orphan.clone() {
            drop(st);
            let seen = o.seen();
            st = self.lock();
            if let Seen::Unknown(why) = seen {
                return Err(self.cannot_be_known(&mut st, at, op, &why));
            }
        }
        let i = &st.instances[at];
        // Only a server that serves can have a turn to wait for.
        if (i.p.state.answers() || i.orphan.is_some()) && !st.op(op).is_some_and(|o| o.now) {
            st = self.drain(st, at, op)?;
        }
        // The lock is held from here to the first signal. Whoever was told that it is taken back keeps the server.
        if st.cancelled(op) {
            return Err(cancelled());
        }
        st.phase(op, Phase::Stopping);
        self.bring_down(st, at, op, Signal::SIGTERM)
    }

    /// End the process, beginning with `first`. This has an end in any case: one that does not go is `stuck`.
    fn bring_down<'a>(&'a self, mut st: MutexGuard<'a, St>, at: usize, op: &str, first: Signal) -> Result<EndedBy, ApiError> {
        if !st.instances[at].running() {
            return Ok(EndedBy::AlreadyStopped);
        }
        let i = &mut st.instances[at];
        i.stop_asked = true;
        if i.orphan.is_none() {
            self.set_state(i, State::Stopping);
        }
        self.changed.notify_all();
        let mut sent: Option<(Signal, Instant)> = None;
        let mut trouble = None;
        while st.instances[at].running() || st.instances[at].p.state == State::Stopping {
            // What has to be asked of the system can take long, and others need the lock.
            if let Some(o) = st.instances[at].orphan.clone() {
                drop(st);
                let seen = o.seen();
                st = self.lock();
                if seen == Seen::Gone {
                    // Nobody else notices the end of a process that is not a child.
                    let i = &mut st.instances[at];
                    i.orphan = None;
                    i.forget_process();
                    i.p.failure = None;
                    self.set_state(i, State::Stopped);
                    if st.op(op).is_none_or(|o| o.p.kind != Kind::Pause) {
                        st.settle(op);
                    }
                    self.save_or_say(&st);
                    break;
                }
                if let Seen::Unknown(why) = seen {
                    return Err(self.cannot_be_known(&mut st, at, op, &why));
                }
            }
            let due = match sent {
                None => Some(first),
                Some((Signal::SIGTERM, when)) if when.elapsed() >= self.limits.stop_kill_after => Some(Signal::SIGKILL),
                _ => None,
            };
            if let Some(s) = due {
                let r = match st.instances[at].orphan.clone() {
                    Some(o) => {
                        drop(st);
                        let r = o.signal(s);
                        st = self.lock();
                        r
                    }
                    None => st.instances[at].signal(s),
                };
                sent = Some((s, Instant::now()));
                let i = &mut st.instances[at];
                match r {
                    Ok(there) => i.sigkilled |= there && s == Signal::SIGKILL,
                    Err(why) => {
                        self.events.write("signal_failed", json!({"instance_id": i.p.instance_id, "signal": s.as_str(), "reason": why}));
                        trouble = Some(format!("{s} could not be sent to it: {why}"));
                    }
                }
            }
            if sent.is_some_and(|(s, when)| s == Signal::SIGKILL && when.elapsed() >= self.limits.killed_wait) {
                st.instances[at].stuck = true;
                st.settle(op);
                self.changed.notify_all();
                let m = trouble.unwrap_or_else(|| format!("it has not ended {} s after SIGKILL", self.limits.killed_wait.as_secs()));
                let m = format!("{m}. It is still listed, with its pid");
                let i = &st.instances[at].p;
                self.events.write("not_ended", json!({"instance_id": i.instance_id, "pid": i.pid, "reason": m}));
                return Err(ApiError::new(Code::Internal, m));
            }
            st = self.wait(st, Duration::from_millis(50));
        }
        let i = &st.instances[at];
        Ok(ended_by(i.ended, i.sigkilled))
    }

    fn who_has(&self, port: u16) -> ApiError {
        if port_free(port) {
            let why = "another user's Dojo keeps it for a Runner that loads, or a program uses it for UDP";
            return ApiError::new(Code::PortInUse, format!("port {port} is taken: {why}")).retryable().with("port", port);
        }
        port_taken(port, probe::identify(SocketAddr::from((Ipv4Addr::LOCALHOST, port)), self.limits.health_timeout))
    }

    fn env(&self) -> &Env {
        self.env.get_or_init(|| {
            let (env, why) = setup::shell_env(&self.program, &self.outside.around, self.limits.shell_env_timeout);
            self.events.write("environment", json!({"from_login_shell": why.is_none(), "reason": why}));
            env
        })
    }

    fn do_start(self: &Arc<Self>, at: usize, op: &str) -> Result<(), ApiError> {
        self.do_start_checked(at, op, None)
    }

    fn do_start_checked(self: &Arc<Self>, at: usize, op: &str, expected: Option<(String, Profile)>) -> Result<(), ApiError> {
        if let Err(e) = self.launch(at, op, expected.as_ref()) {
            let mut st = self.lock();
            let i = &mut st.instances[at];
            if e.code == Code::ProfileConflict && i.p.pause.is_some() {
                st.settle(op);
                return Err(e);
            }
            if e.code != Code::Cancelled {
                // One that could not be ended is still there, and all that is known of it stays until it is gone.
                if !i.running() {
                    i.forget_process();
                }
                i.p.failure = Some(Failure { code: e.code, message: e.message.clone(), exit_code: None, signal: None, log_tail: vec![] });
                self.set_state(i, State::Failed);
                st.settle(op);
                self.save_or_say(&st);
            }
            return Err(e);
        }
        let mut st = self.lock();
        loop {
            let i = &st.instances[at];
            match (i.p.state, &i.p.failure) {
                (s, _) if s.answers() => return Ok(()),
                (State::Failed, Some(f)) => {
                    return Err(ApiError { retryable: f.code == Code::PortInUse, ..ApiError::new(f.code, f.message.clone()) });
                }
                _ => {}
            }
            if st.cancelled(op) {
                // A stop that overtook this has the process to end. Without one it is ended here.
                if st.instances[at].p.operation_id.as_deref() == Some(op) {
                    st.phase(op, Phase::Stopping);
                    self.bring_down(st, at, op, Signal::SIGTERM)?;
                    self.lock().settle(op);
                }
                return Err(cancelled());
            }
            st = self.wait(st, Duration::from_secs(1));
        }
    }

    /// Everything up to a running process. What can be refused is refused before anything is started.
    fn launch(self: &Arc<Self>, at: usize, op: &str, expected: Option<&(String, Profile)>) -> Result<(), ApiError> {
        let (instance_id, profile_id, fixed, resume_port) = {
            let st = self.lock();
            let i = &st.instances[at];
            (i.p.instance_id.clone(), i.p.profile.clone().unwrap_or_default(), i.fixed_port, i.resume_port)
        };
        let is_resume = {
            let mut st = self.lock();
            st.op(op).is_some_and(|o| o.p.kind == Kind::Resume)
        };
        let stale_conflict = |exp_id: &str, exp_prof: &Profile| {
            ApiError::new(Code::ProfileConflict, format!("profile {} changed before launch; ask resume again", exp_prof.profile_id))
                .retryable()
                .with("instance_id", exp_id)
                .with("profile", exp_prof.profile_id.as_str())
        };
        if let Some((exp_id, exp_prof)) = expected
            && (&instance_id != exp_id || profile_id != exp_prof.profile_id)
        {
            return Err(stale_conflict(exp_id, exp_prof));
        }
        let profile = Profile::load(&self.paths.profiles(), &profile_id)?;
        if let Some((exp_id, exp_prof)) = expected
            && &profile != exp_prof
        {
            return Err(stale_conflict(exp_id, exp_prof));
        }
        if !profile.model_path().is_file() {
            return Err(ApiError::new(Code::ModelNotFound, format!("no model file at {}", profile.model_path().display())));
        }
        process::cpu_runs_runner()?;
        let env = self.env();
        let binary = setup::select_binary(&self.paths, env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str()))?;
        let checks = releases::checks_of(&self.paths, &binary);
        let version = setup::check_version(&binary, profile.min_runner.as_deref(), env, self.limits.version_timeout)?;

        let mut st = self.lock();
        if st.cancelled(op) {
            return Err(cancelled());
        }
        if let Some((exp_id, exp_prof)) = expected {
            let same_inst =
                st.instances[at].p.instance_id == *exp_id && st.instances[at].p.profile.as_deref() == Some(exp_prof.profile_id.as_str());
            let now_prof = Profile::load(&self.paths.profiles(), &exp_prof.profile_id)?;
            if !same_inst || &now_prof != exp_prof {
                return Err(stale_conflict(exp_id, exp_prof));
            }
            if !exp_prof.model_path().is_file() {
                return Err(ApiError::new(Code::ModelNotFound, format!("no model file at {}", exp_prof.model_path().display())));
            }
        }
        // A restart has its port still, and wants that one or none. A resume tries its paused port first, and
        // takes another free managed port when something else took that one meanwhile.
        let any_managed = || {
            self.limits.ports_managed.clone().find_map(Port::claim).ok_or_else(|| {
                ApiError::new(
                    Code::PortInUse,
                    format!("no port is free from {} to {}", self.limits.ports_managed.start(), self.limits.ports_managed.end()),
                )
                .retryable()
            })
        };
        let port = if is_resume {
            match resume_port.or(fixed).and_then(Port::claim_this) {
                Some(p) => p,
                None => any_managed()?,
            }
        } else {
            let (wanted, held) = match st.instances[at].port.take() {
                Some(p) => (Some(p.number), Some(p).filter(|p| port_free(p.number))),
                None => (fixed, None),
            };
            match (held, wanted) {
                (Some(p), _) => p,
                (None, Some(p)) => match Port::claim_this(p) {
                    Some(p) => p,
                    None => {
                        let ours = st.instances.iter().find(|i| i.port.as_ref().is_some_and(|had| had.number == p));
                        if let Some(i) = ours {
                            return Err(ApiError::new(Code::PortInUse, format!("port {p} is taken by {}", i.p.name))
                                .retryable()
                                .with("port", p));
                        }
                        drop(st);
                        return Err(self.who_has(p));
                    }
                },
                (None, None) => any_managed()?,
            }
        };
        let number = port.number;
        st.instances[at].port = Some(port);

        let arguments = profile.arguments(number, std::process::id());
        let output = Output::new(&self.paths.logs().join(&st.instances[at].p.instance_id), self.limits.log_cap, self.limits.log_keep)
            .map_err(|e| ApiError::internal("the log", e))?;
        let i = &mut st.instances[at];
        i.forget_process();
        i.p.failure = None;
        i.p.port = Some(number);
        i.p.url_here = Some(format!("http://127.0.0.1:{number}"));
        i.p.binary = Some(binary.to_string_lossy().into_owned());
        i.p.binary_checks = checks;
        i.p.runner_version = Some(version);
        i.arguments = arguments.iter().map(|a| a.to_string_lossy().into_owned()).collect();
        i.environment_names = env.keys().map(|k| k.to_string_lossy().into_owned()).collect();
        i.profile = Some(profile);
        (i.stop_asked, i.sigkilled, i.stuck, i.active, i.missed) = (false, false, false, State::Serving, 0);
        (i.refused, i.fresh, i.last_poll, i.load_generation, i.ended) = (None, None, None, None, None);
        // On disk before there is a process, so that a disk that takes nothing starts nothing.
        self.save(&st).map_err(|e| ApiError::internal("managed.json", e))?;

        let mut command = Command::new(&binary);
        command.args(&arguments).env_clear().envs(env).current_dir("/");
        let (child, written) =
            process::spawn_piped(command).map_err(|e| ApiError::new(Code::NoBinary, format!("cannot start {}: {e}", binary.display())))?;
        output.read(written);
        let pid = child.id();
        let i = &mut st.instances[at];
        i.output = Some(output);
        i.child = Some(child);
        i.p.pid = Some(pid);
        i.p.started_at = Some(now());
        self.set_state(i, State::Starting);
        st.phase(op, Phase::Loading);
        // On a Mac another program has to be asked for this. Nobody collects the child before its keeper runs, so
        // the number is its own until then.
        drop(st);
        let start = process::start_time(pid);
        let mut st = self.lock();
        st.instances[at].process_start = start;
        // Without its pid on the disk, nobody could find it after this supervisor. So it does not go on then.
        let recorded = self.save(&st);
        let me = self.clone();
        std::thread::spawn(move || me.keep(at, number, pid));
        if let Err(e) = recorded {
            return Err(self.not_recorded(st, at, op, e));
        }
        self.changed.notify_all();
        Ok(())
    }

    /// A process was started, and its pid is nowhere on the disk. It has done nothing yet, so it ends at once.
    fn not_recorded<'a>(&'a self, st: MutexGuard<'a, St>, at: usize, op: &str, why: std::io::Error) -> ApiError {
        let mut e = ApiError::internal("managed.json", why);
        if let Err(left) = self.bring_down(st, at, op, Signal::SIGKILL) {
            e.message += &format!(". The process that was started is there still: {}", left.message);
        }
        e
    }

    // ------------------------------------------------------------- one process

    fn keep(&self, at: usize, port: u16, pid: u32) {
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
        loop {
            let (state, generation) = {
                let mut st = self.lock();
                #[cfg(test)]
                if self.blind.load(std::sync::atomic::Ordering::SeqCst) {
                    drop(self.wait(st, Duration::from_millis(20)));
                    continue;
                }
                let i = &mut st.instances[at];
                let start = i.process_start.clone();
                let ended = match i.child.as_mut().map(Child::try_wait) {
                    Some(r) => what_became(r, || process::may_run(pid, start.as_deref())),
                    None => Some(Ended { code: None, signal: None }),
                };
                if let Some(ended) = ended {
                    (i.child, i.collecting) = (None, true);
                    let output = i.output.clone();
                    drop(st);
                    if let Some(o) = output {
                        o.wait_closed(Duration::from_secs(1));
                    }
                    return self.finish(at, ended);
                }
                let (tick, every) = match i.p.state {
                    State::Starting => (50, Some(self.limits.health_poll_starting)),
                    State::Draining => {
                        let poll =
                            self.limits.health_poll_starting.min(self.limits.yield_quiet_interval / 2).max(Duration::from_millis(10));
                        (25, Some(poll))
                    }
                    s if s.answers() => (250, Some(self.limits.health_poll_serving)),
                    // The port closes at SIGTERM, so there is nothing to ask. Only the end is waited for.
                    _ => (20, None),
                };
                if every.is_none_or(|e| i.last_poll.is_some_and(|t| t.elapsed() < e)) {
                    drop(self.wait(st, Duration::from_millis(tick)));
                    continue;
                }
                i.last_poll = Some(Instant::now());
                (i.p.state, i.load_generation)
            };
            let asked = Instant::now();
            let health = probe::health(addr, self.limits.health_timeout);
            let more = match &health {
                Ok(h) if state == State::Starting || (h.load_generation != generation && h.resident != Resident::Unloaded) => {
                    Some(probe::capabilities(addr, self.limits.health_timeout))
                }
                _ => None,
            };
            // Only a Runner that says that it is another process is one. A strange answer can come from the right
            // one too, while it starts. If something else has the port, the right one finds that out when it
            // binds, and ends with it.
            let said = more.as_ref().and_then(|m| m.as_ref().ok());
            if said.is_some_and(|c| c.pid != Some(pid)) && state != State::Starting {
                // It served before, and something else answers there now. What that says is not about this one.
                self.silent(at);
                continue;
            }
            let foreign = said.is_some_and(|c| c.pid.is_some_and(|p| p != pid));
            let who = if foreign { probe::identify(addr, self.limits.health_timeout) } else { None };
            if foreign && who.as_ref().is_some_and(|w| w.pid.is_some_and(|p| p != pid)) {
                let mut st = self.lock();
                let i = &mut st.instances[at];
                if i.p.state == State::Starting {
                    // Ours still loads a model it will never serve. It has no turn to lose.
                    i.refused = Some(port_taken(port, who));
                    let _ = i.signal(Signal::SIGKILL);
                }
                continue;
            }
            // It serves when it has said itself that it is this process.
            self.apply(at, asked, health, more.and_then(Result::ok).filter(|c| c.pid == Some(pid)));
        }
    }

    /// A question without an answer that is its own.
    fn silent(&self, at: usize) {
        let mut st = self.lock();
        let i = &mut st.instances[at];
        if i.p.state.answers() || i.p.state == State::Draining {
            i.missed += 1;
            if i.missed >= self.limits.missed_polls && i.p.warnings.is_empty() {
                i.p.warnings = vec!["not_answering".into()];
                i.p.active_requests = None;
                self.changed.notify_all();
            }
        }
    }

    fn apply(&self, at: usize, asked: Instant, health: Result<Health, ProbeError>, more: Option<Capabilities>) {
        let Ok(h) = health else { return self.silent(at) };
        let mut st = self.lock();
        let i = &mut st.instances[at];
        if !i.p.state.answers() && !matches!(i.p.state, State::Starting | State::Draining) {
            return;
        }
        if i.p.state == State::Starting && (more.is_none() || !h.ok) {
            return;
        }
        i.missed = 0;
        i.p.warnings.clear();
        i.p.active_requests = h.active_requests;
        i.last_rss_bytes = h.rss_bytes.or(i.last_rss_bytes);
        i.last_footprint_bytes = h.phys_footprint_bytes.or(i.last_footprint_bytes);
        i.fresh = Some(asked);
        if let Some(c) = more {
            i.load_generation = h.load_generation;
            i.p.runner_version = c.version.or(i.p.runner_version.take());
            i.p.slots = c.slots;
            i.p.context = c.context.or(i.p.context);
            i.p.resident_model = c.resident;
        }
        match &h.resident {
            Resident::Loaded(m) => i.p.resident_model = Some(m.clone()),
            Resident::Unloaded => i.p.resident_model = None,
            Resident::NotSaid => {}
        }
        i.active = match h.resident {
            Resident::Unloaded if h.loading => State::Loading,
            Resident::Unloaded => State::Unloaded,
            _ => State::Serving,
        };
        let is = i.active;
        let first = i.p.state == State::Starting;
        if i.p.state != State::Draining {
            self.set_state(i, is);
        }
        if first {
            let resumed = st.current_op(at).is_some_and(|o| o.p.kind == Kind::Resume);
            if resumed {
                st.instances[at].p.pause = None;
            }
            if let Some(o) = st.current_op(at).filter(|o| o.p.phase == Phase::Loading) {
                o.settled = true;
            }
            self.save_or_say(&st);
        }
        self.changed.notify_all();
    }

    fn finish(&self, at: usize, ended: Ended) {
        let mut st = self.lock();
        let i = &mut st.instances[at];
        i.ended = Some(ended);
        i.collecting = false;
        let tail = i.output.as_ref().map(|o| o.tail()).unwrap_or_default();
        let next = if i.stop_asked {
            i.p.failure = None;
            State::Stopped
        } else {
            let (code, message) = why_ended(ended, i.p.state == State::Starting, i.refused.take(), &tail);
            i.p.failure = Some(Failure { code, message, exit_code: ended.code, signal: ended.signal, log_tail: tail });
            State::Failed
        };
        i.forget_process();
        self.set_state(i, next);
        // The stop inside a restart is only its first half, and a pause still measures memory after the stop.
        if next == State::Failed || st.current_op(at).is_none_or(|o| o.p.kind != Kind::Restart) {
            st.instances[at].port = None;
            if let Some(o) = st.current_op(at).filter(|o| o.p.phase != Phase::Queued && o.p.kind != Kind::Pause) {
                o.settled = true;
            }
        }
        self.save_or_say(&st);
        self.changed.notify_all();
    }

    // ------------------------------------------------------ lifetimes and reads

    pub fn client_came(&self) {
        self.lock().clients += 1;
    }

    /// A connection ended. `desktop` says that the app was on it without saying `desktop.quit`: that is a crash, or a
    /// window that comes back in a moment.
    pub fn client_left(&self, desktop: bool) {
        let mut st = self.lock();
        st.clients -= 1;
        if let Some(d) = st.desktop.as_mut().filter(|_| desktop) {
            d.connections -= 1;
            if d.connections == 0 {
                d.gone = Some(Instant::now());
            }
        }
        self.changed.notify_all();
    }

    pub fn desktop_came(&self) {
        let mut st = self.lock();
        let d = st.desktop.get_or_insert_default();
        (d.connections, d.gone) = (d.connections + 1, None);
        // It was away for long, and a turn still runs that its servers wait for. They go on.
        let ops: Vec<_> = st.instances.iter().filter(|i| i.is_the_apps()).filter_map(|i| i.p.operation_id.clone()).collect();
        for id in ops {
            if let Some(o) = st.op(&id).filter(|o| !o.settled && matches!(o.p.phase, Phase::Queued | Phase::Draining))
                && o.lost.take().is_some()
            {
                o.cancel |= o.asked.is_none();
            }
        }
        self.changed.notify_all();
    }

    /// The app quits: what was started in it stops now. With a second window of another process still there,
    /// nothing says which of the two started each instance, so they stay until the last one quits.
    pub fn desktop_quit(self: &Arc<Self>) -> Vec<Operation> {
        let mut st = self.lock();
        let Some(d) = &mut st.desktop else { return vec![] };
        d.connections -= 1;
        if d.connections > 0 {
            return vec![];
        }
        st.desktop = None;
        self.stop_desktop_instances(&mut st, false)
    }

    /// A quit was confirmed by a person, and stops them at once. When the app is `lost`, nobody decided anything,
    /// and something else may be using a server. So a turn that runs may end, for as long as a stop waits.
    fn stop_desktop_instances(self: &Arc<Self>, st: &mut St, lost: bool) -> Vec<Operation> {
        self.changed.notify_all();
        let which: Vec<usize> = st
            .instances
            .all
            .iter()
            .filter(|(_, i)| i.is_the_apps() && (i.running() || i.p.operation_id.is_some()))
            .map(|(at, _)| *at)
            .collect();
        let mut ops = vec![];
        for at in which {
            if let Some(op) = st.current_op(at)
                && op.p.kind == Kind::Pause
                && !op.cancel
                && !op.settled
            {
                if lost {
                    let wait = Wait { since: Instant::now(), limit: self.limits.drain_timeout_default };
                    op.lost = op.lost.or(Some(wait));
                } else {
                    op.now = true;
                }
                ops.push(op.p.clone());
                self.changed.notify_all();
                continue;
            }
            ops.extend(self.stop_at(st, at, Kind::Stop, !lost, None, lost));
        }
        ops
    }

    // Housekeeping and an expiring stop compete for this lock. Both must see
    // the same loss before deciding which waits still apply.
    fn notice_desktop_loss(self: &Arc<Self>, st: &mut St) {
        if st.desktop.as_ref().and_then(|d| d.gone).is_some_and(|t| t.elapsed() >= self.limits.desktop_grace) {
            self.events.write("desktop_lost", json!({}));
            st.desktop = None;
            self.stop_desktop_instances(st, true);
        }
    }

    fn housekeeping(self: Arc<Self>) {
        let mut looked = Instant::now();
        loop {
            if looked.elapsed() >= self.limits.health_poll_serving {
                self.look_for_orphans();
                looked = Instant::now();
            }
            let mut st = self.lock();
            if st.over {
                return;
            }
            self.notice_desktop_loss(&mut st);
            if st.clients > 0 || st.at_work() || st.closing {
                st.idle_since = None;
            } else if st.idle_since.get_or_insert_with(Instant::now).elapsed() >= self.limits.supervisor_idle_exit {
                (st.closing, st.over) = (true, true);
                self.changed.notify_all();
                return;
            }
            drop(self.wait(st, Duration::from_millis(200)));
        }
    }

    pub fn operation(&self, id: &str, wait: bool) -> Result<Operation, ApiError> {
        let mut st = self.lock();
        loop {
            match st.op(id) {
                None => return Err(ApiError::new(Code::NotFound, format!("no operation {id}"))),
                Some(o) if !wait || o.p.phase.over() => return Ok(o.p.clone()),
                Some(_) => st = self.wait(st, Duration::from_secs(1)),
            }
        }
    }

    pub fn instances(&self) -> Result<Vec<Instance>, ApiError> {
        let st = self.lock();
        st.open()?;
        Ok(self.list(&st))
    }

    fn list(&self, st: &St) -> Vec<Instance> {
        let selected = self
            .env
            .get()
            .and_then(|env| setup::select_binary(&self.paths, env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str())).ok());
        st.instances
            .iter()
            .map(|i| {
                let mut p = i.p.clone();
                if i.orphan.as_ref().is_some_and(|o| !o.has_handle()) {
                    p.warnings.push("no_process_handle".into());
                }
                if i.child.is_some() {
                    if let Some(now) = &selected
                        && p.binary.as_deref() != Some(&*now.to_string_lossy())
                    {
                        p.restart_needed.push("version".into());
                    }
                    if let (Some(id), Some(was)) = (&p.profile, &i.profile)
                        && Profile::load(&self.paths.profiles(), id).is_ok_and(|now| now.arguments(0, 0) != was.arguments(0, 0))
                    {
                        p.restart_needed.push("profile".into());
                    }
                }
                p
            })
            .collect()
    }

    /// Resolve once for a launch. Changing the role later has no effect on a connection already given out.
    /// The choice of an instance and queuing its start are one critical section, including on first use.
    pub fn resolve_role(self: &Arc<Self>, request: crate::roles::Resolve, by: StartedBy) -> Result<Value, ApiError> {
        use crate::roles::{Harness, Role};
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        if request.base_revision.is_some_and(|revision| roles.revision != revision) {
            return Err(ApiError::new(Code::RoleConflict, "the selected role changed. Refresh before starting it"));
        }
        let role = match (request.role, request.harness) {
            (Some(r), None) => r,
            (None, Some(Harness::Pi)) => roles.harness_roles.pi,
            (None, Some(Harness::Deshi)) => roles.harness_roles.deshi,
            _ => return Err(ApiError::new(Code::InvalidRequest, "resolve one role or one harness")),
        };
        let (effective, target) = match (role, roles.roles.helper.as_ref()) {
            (Role::Helper, Some(helper)) => (Role::Helper, helper),
            _ => (Role::Primary, roles.roles.primary.as_ref().ok_or_else(|| ApiError::new(Code::RoleNotSet, "Primary is not set"))?),
        };
        let mut answer = json!({"role":role,"effective_role":effective,"revision":roles.revision,
            "instance_id":null,"endpoint_id":target.endpoint_id,"url":null,"target":null,"wait":null});
        if let Some(id) = &target.endpoint_id {
            let e = st
                .endpoints
                .iter()
                .find(|e| &e.endpoint_id == id)
                .ok_or_else(|| ApiError::new(Code::NotFound, "no attached server for this role"))?;
            if !e.reachable {
                return Err(ApiError::new(Code::Unreachable, "the attached server does not answer").retryable());
            }
            answer["url"] = json!(e.url);
            answer["target"] = json!({"model":e.resident_model,"context":e.context,"slots":e.slots});
            return Ok(answer);
        }
        let profile = target.profile_id.clone().ok_or_else(|| ApiError::new(Code::RoleNotSet, "no profile for this role"))?;
        let existing = st
            .instances
            .iter()
            .filter(|i| i.p.profile.as_ref() == Some(&profile))
            .min_by_key(|i| (!i.p.state.answers(), i.p.state != State::Starting));
        let name = if let Some(i) = existing {
            // Pause is durable before the process starts draining. Even while it
            // still answers, a new pane must not be sent to this server.
            if let Some(pause) = &i.p.pause {
                return Err(ApiError::new(Code::RolePaused, format!("{} is paused. Resume it before connecting", i.p.name))
                    .with("instance_id", i.p.instance_id.clone())
                    .with("since", pause.since.clone()));
            }
            if i.orphan.is_some() || i.stuck {
                return Err(ApiError::new(Code::Orphan, "resolve the previous process before using this role"));
            }
            if i.p.state.answers() && i.p.url_here.is_some() {
                answer["url"] = json!(i.p.url_here);
                answer["instance_id"] = json!(i.p.instance_id);
                answer["target"] = json!({"model":i.p.resident_model,"context":i.p.context,"slots":i.p.slots,
                    "load_generation":i.load_generation,"started_at":i.p.started_at});
                return Ok(answer);
            }
            i.p.name.clone()
        } else {
            // A legal profile id can look like an instance id. Shorten long ASCII names for the suffix.
            let mut name = profile.clone();
            let mut suffix = 2u64;
            while check_name(&name).is_err() || st.instances.named(&name).is_some() || st.endpoints.iter().any(|e| e.name == name) {
                name = alternate_name(&profile, suffix);
                suffix += 1;
            }
            name
        };
        let op = self.start_locked(&mut st, &name, Some(&profile), None, by)?;
        answer["instance_id"] = json!(op.target);
        answer["wait"] = json!(op.operation_id);
        Ok(answer)
    }

    pub fn role_request(&self, request: crate::roles::Request) -> Result<Value, ApiError> {
        let mut st = self.lock();
        st.open()?;
        let current = st.roles.get()?;
        let next = current.edit(&self.paths, &st.endpoints, request)?;
        if current.revision != next.revision {
            st.roles = crate::roles::Stored(Ok(next));
            self.changed.notify_all();
        }
        Ok(st.roles.status())
    }

    pub fn profile_request(&self, request: crate::profiles::Request) -> Result<Value, ApiError> {
        let st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        crate::profiles::apply(&self.paths.profiles(), request, |id| {
            roles.uses_profile(id) || st.instances.iter().any(|i| i.p.profile.as_deref() == Some(id))
        })
    }

    /// List cached models via the selected Runner without holding the supervisor lock while waiting.
    pub fn inventory_list(&self, digests: bool) -> Result<Value, ApiError> {
        self.lock().open()?;
        crate::fit::inventory(&self.paths, self.env(), &self.limits, digests)
    }

    /// Check whether an existing local-file profile fits on this machine without holding the supervisor lock while waiting.
    pub fn fit_check(&self, profile_id: &str) -> Result<Value, ApiError> {
        let running = {
            let st = self.lock();
            st.open()?;
            st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect()
        };
        let profile = Profile::load(&self.paths.profiles(), profile_id)?;
        crate::fit::check_profile(&self.paths, self.env(), &self.limits, &profile, running)
    }

    pub fn status(&self) -> Result<Value, ApiError> {
        let st = self.lock();
        st.open()?;
        Ok(self.status_of(&st))
    }

    fn status_of(&self, st: &St) -> Value {
        json!({
            "supervisor": self.info,
            "roles":st.roles.status(),
            "instances": self.list(st),
            "endpoints": st.endpoints,
            "operations": st.operations.iter().map(|o| &o.p).collect::<Vec<_>>(),
        })
    }

    /// Give the whole status to `tell`, then every object that has changed since it was last told, until `tell`
    /// or `go_on` says no.
    ///
    /// What is compared is the state, so there is no queue to run full: a client that reads slowly misses what
    /// came in between, and never what holds now.
    pub fn watch(&self, topics: &[Topic], go_on: &dyn Fn() -> bool, tell: &mut dyn FnMut(Told) -> bool) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let (mut had, first) = (self.objects(&st, topics), self.status_of(&st));
        drop(st);
        if !tell(Told::First(first)) {
            return Ok(());
        }
        loop {
            st = self.lock();
            let now = loop {
                if !go_on() || st.over {
                    return Ok(());
                }
                let now = self.objects(&st, topics);
                if now.len() != had.len() || now.iter().any(|(k, v)| !had.get(k).is_some_and(|h| same(h, v))) {
                    break now;
                }
                st = self.wait(st, Duration::from_secs(1));
            };
            drop(st);
            for (key, v) in &now {
                if !had.get(key).is_some_and(|h| same(h, v)) && !tell(Told::Changed(key.0, v.clone())) {
                    return Ok(());
                }
            }
            for (topic, id) in had.keys().filter(|k| !now.contains_key(*k)) {
                if !tell(Told::Removed(*topic, id.clone())) {
                    return Ok(());
                }
            }
            had = now;
        }
    }

    fn objects(&self, st: &St, topics: &[Topic]) -> BTreeMap<(Topic, String), Value> {
        let mut all = BTreeMap::new();
        for topic in topics {
            match topic {
                Topic::Role => {
                    all.insert((*topic, "roles".to_string()), st.roles.status());
                }
                Topic::Instance => all.extend(self.list(st).into_iter().map(|i| ((*topic, i.instance_id.clone()), json!(i)))),
                Topic::Operation => all.extend(st.operations.iter().map(|o| ((*topic, o.p.operation_id.clone()), json!(o.p)))),
                Topic::Endpoint => all.extend(st.endpoints.iter().map(|e| ((*topic, e.endpoint_id.clone()), json!(e)))),
            }
        }
        all
    }

    /// The last lines of an instance's newest run, and a cursor for what comes after them.
    pub fn log(&self, who: &str, lines: usize) -> Result<(String, Cursor, Lines), ApiError> {
        let id = {
            let st = self.lock();
            st.open()?;
            st.instances[st.find(who)?].p.instance_id.clone()
        };
        let (cursor, lines) = Cursor::tail(&self.paths.logs().join(&id), lines).map_err(|e| ApiError::internal("the log", e))?;
        Ok((id, cursor, lines))
    }

    pub fn has_instance(&self, id: &str) -> bool {
        self.lock().find(id).is_ok()
    }

    // ----------------------------------------------------------------- versions

    /// Fetch a version and put it beside the others. A start uses the newest one, unless one is selected.
    pub fn install(self: &Arc<Self>, version: &str) -> Result<Operation, ApiError> {
        releases::check(version)?;
        let mut st = self.lock();
        st.open()?;
        let same = |o: &&Op| o.p.kind == Kind::Install && o.p.target == version && !o.p.phase.over() && !o.cancel;
        if let Some(o) = st.operations.iter().find(same) {
            return Ok(o.p.clone());
        }
        // One that was cancelled a moment ago still clears up after itself, in the same folder.
        let before: Vec<String> = st
            .operations
            .iter()
            .filter(|o| o.p.kind == Kind::Install && o.p.target == version && !o.p.phase.over())
            .map(|o| o.p.operation_id.clone())
            .collect();
        let p = self.enlist(&mut st, Kind::Install, version.into(), false);
        self.changed.notify_all();
        let (me, id, version) = (self.clone(), p.operation_id.clone(), version.to_string());
        std::thread::spawn(move || {
            for b in before {
                let _ = me.operation(&b, true);
            }
            me.lock().phase(&id, Phase::Fetching);
            me.changed.notify_all();
            let told = std::cell::Cell::new(None::<Instant>);
            let progress = |done_bytes, total_bytes| {
                if told.get().is_none_or(|t| t.elapsed() >= me.limits.progress_every) || Some(done_bytes) == total_bytes {
                    told.set(Some(Instant::now()));
                    if let Some(o) = me.lock().op(&id) {
                        o.p.progress = Some(Progress { done_bytes, total_bytes });
                    }
                    me.changed.notify_all();
                }
            };
            let cancel = || me.lock().cancelled(&id);
            let result = releases::install(&me.outside.runner, &me.paths, me.env(), &me.limits, &version, &cancel, &progress);
            let mut st = me.lock();
            me.close(&mut st, &id, result.map(|_| None));
        });
        Ok(p)
    }

    fn next_start(&self) -> Result<PathBuf, ApiError> {
        setup::select_binary(&self.paths, self.env().get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str()))
    }

    pub fn versions(&self) -> Value {
        let selected = std::fs::read_to_string(self.paths.selected()).unwrap_or_default().trim().to_string();
        let versions: Vec<_> = releases::installed(&self.paths)
            .into_iter()
            .map(|(version, binary)| json!({"version": version, "binary": binary, "binary_checks": releases::checks_of(&self.paths, &binary)}))
            .collect();
        let next = self.next_start();
        json!({
            "versions": versions,
            "selected": Some(selected).filter(|s| !s.is_empty()),
            "next_start": next.as_ref().ok(),
            "error": next.as_ref().err(),
        })
    }

    /// The newest release, asked for again when the last answer is older than `max_age`.
    pub fn version_check(&self, max_age: Duration) -> Result<Value, ApiError> {
        let file = self.paths.latest();
        let fresh = std::fs::metadata(&file)
            .and_then(|m| m.modified())
            .is_ok_and(|t| SystemTime::now().duration_since(t).is_ok_and(|age| age < max_age));
        let known = std::fs::read_to_string(&file).ok().filter(|_| fresh).and_then(|t| serde_json::from_str::<Value>(&t).ok());
        let mut v = match known.filter(|v| v["version"].is_string()) {
            Some(v) => v,
            None => {
                let version = releases::latest(&self.outside.runner, self.env(), self.limits.download_stall)?;
                let v = json!({"version": version, "url": self.outside.runner.page(&version), "checked_at": now()});
                if let Err(e) = setup::write_private(&file, &v.to_string()) {
                    self.events.write("record_not_written", json!({"error": e.to_string()}));
                }
                v
            }
        };
        let installed = releases::installed(&self.paths).iter().any(|(had, _)| v["version"] == json!(had));
        v["installed"] = json!(installed);
        Ok(v)
    }

    /// Choose what the next starts use: a version that is installed, `path` for the one on the PATH, or
    /// `newest` for no choice.
    pub fn version_select(&self, which: &str) -> Result<Value, ApiError> {
        if which != "newest" {
            if which != "path" && !releases::installed(&self.paths).iter().any(|(v, _)| v == which) {
                return Err(ApiError::new(Code::NotFound, format!("Runner {which} is not installed")));
            }
            if which != "path" {
                let binary = self.paths.versions().join(which).join("runner");
                setup::check_version(&binary, None, self.env(), self.limits.version_timeout)?;
            }
        }
        let write = |e| ApiError::internal("the selection", e);
        match which {
            "newest" => match std::fs::remove_file(self.paths.selected()) {
                Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(write(e)),
                _ => {}
            },
            _ => setup::write_private(&self.paths.selected(), which).map_err(write)?,
        }
        self.events.write("version_selected", json!({"version": which}));
        self.changed.notify_all();
        Ok(self.versions())
    }

    // ---------------------------------------------------------------- endpoints

    /// Add a server somebody else runs. It is looked at and never touched.
    pub fn endpoint_add(&self, url: &str, name: Option<&str>) -> Result<Endpoint, ApiError> {
        let addr = parse_url(url)?;
        name.map_or(Ok(()), check_name)?;
        let seen = probe::identify(addr, self.limits.health_timeout);
        let mut st = self.lock();
        st.open()?;
        let url = format!("http://{addr}");
        if let Some(e) = st.endpoints.iter().find(|e| e.url == url) {
            return Ok(e.clone());
        }
        let pid = seen.as_ref().and_then(|s| s.pid);
        if let Some(i) = st.instances.iter().find(|i| i.p.url_here.as_ref() == Some(&url) || (pid.is_some() && i.p.pid == pid)) {
            return Err(ApiError::new(Code::InvalidRequest, format!("that is {}, which Dojo started itself", i.p.name)));
        }
        let name = name.map_or_else(|| addr.to_string(), str::to_string);
        if st.find(&name).is_ok() || st.endpoints.iter().any(|e| e.name == name) {
            return Err(ApiError::new(Code::InvalidRequest, format!("the name {name} is taken")));
        }
        let mut e = blank_endpoint(self.id(&mut st, "e"), name, url);
        look(&mut e, seen);
        st.endpoints.push(e.clone());
        self.save_or_say(&st);
        Ok(e)
    }

    pub fn endpoint_remove(&self, who: &str) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        if st.endpoints.iter().any(|e| (e.endpoint_id == who || e.name == who) && roles.uses_endpoint(&e.endpoint_id)) {
            return Err(ApiError::new(Code::Busy, "an active role refers to this endpoint"));
        }
        let before = st.endpoints.len();
        st.endpoints.retain(|e| e.endpoint_id != who && e.name != who);
        if st.endpoints.len() == before {
            return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
        }
        self.save_or_say(&st);
        Ok(())
    }

    fn watch_endpoints(self: Arc<Self>) {
        loop {
            let all: Vec<(String, String)> = {
                let st = self.lock();
                if st.over {
                    return;
                }
                st.endpoints.iter().map(|e| (e.endpoint_id.clone(), e.url.clone())).collect()
            };
            for (id, url) in all {
                let seen = parse_url(&url).ok().and_then(|a| probe::identify(a, self.limits.health_timeout));
                if let Some(e) = self.lock().endpoints.iter_mut().find(|e| e.endpoint_id == id) {
                    look(e, seen);
                }
                self.changed.notify_all();
            }
            let until = Instant::now() + self.limits.endpoint_poll;
            while let Some(left) = until.checked_duration_since(Instant::now()) {
                let st = self.lock();
                if st.over {
                    return;
                }
                drop(self.wait(st, left));
            }
        }
    }

    // ---------------------------------------------------------------------- end

    /// Take no more work, stop what runs when that is allowed, and return when nothing does.
    pub fn shutdown(self: &Arc<Self>, stop_instances: bool) -> Result<(), ApiError> {
        let mut st = self.lock();
        if !stop_instances && st.at_work() {
            let names: Vec<_> = st.instances.iter().filter(|i| i.running()).map(|i| i.p.name.clone()).collect();
            let what = if names.is_empty() { "an operation runs" } else { "instances run" };
            return Err(ApiError::new(Code::Busy, format!("{what}. Stop them, or use --stop-instances")).with("instances", names));
        }
        st.closing = true;
        for o in st.operations.iter_mut().filter(|o| o.p.kind == Kind::Install) {
            o.cancel = true;
        }
        loop {
            // Asked again for as long as something runs: a stop that failed leaves its server, and nobody else
            // would come back for it. One that is under way is joined.
            for at in st.instances.all.keys().copied().collect::<Vec<_>>() {
                let i = &st.instances[at];
                if i.running() && !i.stuck || i.p.operation_id.is_some() {
                    if let Some(op) = st.current_op(at)
                        && op.p.kind == Kind::Pause
                        && !op.cancel
                        && !op.settled
                    {
                        op.now = true;
                        self.changed.notify_all();
                        continue;
                    }
                    let _ = self.stop_at(&mut st, at, Kind::Stop, true, None, false);
                }
            }
            if !st.at_work() {
                return Ok(());
            }
            st = self.wait(st, Duration::from_secs(1));
        }
    }

    /// The process may end now.
    pub fn end(&self) {
        let mut st = self.lock();
        (st.closing, st.over) = (true, true);
        self.changed.notify_all();
    }

    pub fn wait_end(&self) {
        let mut st = self.lock();
        while !st.over {
            st = self.wait(st, Duration::from_secs(1));
        }
    }

    pub fn info(&self) -> &SupervisorInfo {
        &self.info
    }

    pub fn is_over(&self) -> bool {
        self.lock().over
    }
}

/// Why a process ended that nobody asked to. Runner has no reason a program can read (gap G2), so for a start
/// it is the last line it marked as an error, in its own words.
fn why_ended(ended: Ended, starting: bool, refused: Option<ApiError>, tail: &[String]) -> (Code, String) {
    if let Some(e) = refused {
        return (e.code, e.message);
    }
    if ended.illegal_instruction() {
        return (Code::CpuUnsupported, "Runner stopped on an instruction this processor does not have".into());
    }
    if ended.signal.is_some() {
        return (Code::Killed, format!("Runner was ended by {ended}"));
    }
    let error = tail.iter().rev().find(|l| l.starts_with("error:"));
    if starting {
        return match error {
            Some(l) if l.starts_with("error: cannot bind") => (Code::PortInUse, l.clone()),
            Some(l) => (Code::ExitedAtStart, l.clone()),
            None => (Code::ExitedAtStart, format!("Runner ended before it served, with {ended} and no error line")),
        };
    }
    if ended.code == Some(3) {
        return (Code::GpuFailed, "the GPU failed, and Runner was told to stop then".into());
    }
    (Code::Exited, format!("Runner ended by itself, with {ended}"))
}

fn blank_endpoint(endpoint_id: String, name: String, url: String) -> Endpoint {
    Endpoint {
        endpoint_id,
        name,
        url,
        origin: "attached".into(),
        reachable: false,
        server: None,
        runner_version: None,
        resident_model: None,
        context: None,
        slots: None,
        checked_at: None,
    }
}

fn look(e: &mut Endpoint, seen: Option<probe::Identity>) {
    e.checked_at = Some(now());
    e.reachable = seen.is_some();
    // What was known of a server that is gone for the moment stays.
    if let Some(s) = seen {
        (e.server, e.runner_version, e.resident_model, e.context, e.slots) = (s.server, s.version, s.model, s.context, s.slots);
    }
}

fn parse_url(url: &str) -> Result<SocketAddr, ApiError> {
    let bad = |why: &str| ApiError::new(Code::InvalidRequest, format!("{url}: {why}"));
    let rest = url.strip_prefix("http://").ok_or_else(|| bad("an address begins with http://"))?;
    let rest = rest.strip_suffix('/').unwrap_or(rest);
    let (host, port) = rest.rsplit_once(':').ok_or_else(|| bad("it has no port"))?;
    let port = port.parse().ok().filter(|p| *p > 0).ok_or_else(|| bad("it has no port"))?;
    let ip = crate::http::loopback(host).ok_or_else(|| bad("only a server on this machine can be added, or one behind a forward to it"))?;
    Ok(SocketAddr::from((ip, port)))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::process::Stdio;

    #[test]
    fn a_busy_pane_belongs_only_to_the_window_that_reported_it() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;
        let b = Bench::new();
        let connect = || {
            let (request, reply) = UnixStream::pair().unwrap();
            request.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let sup = b.me.clone();
            sup.client_came();
            let job = std::thread::spawn(move || {
                let lost = crate::server::client(&sup, reply);
                sup.client_left(lost);
            });
            (BufReader::new(request), job)
        };
        let ask = |sock: &mut BufReader<UnixStream>, op, params| {
            let request = json!({"schema":SCHEMA,"op":op,"params":params});
            writeln!(sock.get_mut(), "{request}").unwrap();
            let mut line = String::new();
            sock.read_line(&mut line).unwrap();
            serde_json::from_str::<Value>(&line).unwrap()["ok"] == true
        };
        let (mut one, t1) = connect();
        let (mut two, t2) = connect();
        let snapshot = |name| json!({"busy":{"i-1":[name]}});
        let premature = ask(&mut one, "pane.use", snapshot("first"));
        let hello = ask(&mut one, "desktop.hello", json!({})) && ask(&mut two, "desktop.hello", json!({}));
        let sent = ask(&mut one, "pane.use", snapshot("first")) && ask(&mut two, "pane.use", snapshot("second"));
        let first = b.me.lock().instances[b.at].busy_panes.clone();
        let cleared = ask(&mut two, "pane.use", json!({"busy":{}}));
        let next = b.me.lock().instances[b.at].busy_panes.clone();
        drop(one);
        t1.join().unwrap();
        let last = b.me.lock().instances[b.at].busy_panes.clone();
        let quit = ask(&mut two, "desktop.quit", json!({}));
        drop(two);
        t2.join().unwrap();
        assert!(!premature && hello && sent && cleared && quit);
        assert_eq!(first, ["first", "second"]);
        assert_eq!(next, ["first"]);
        assert!(last.is_empty());
    }

    #[test]
    fn alternate_names_cannot_look_like_reserved_ids() {
        for profile in ["i-abc", "op-f", "e-192", "h-abc", &"a".repeat(64)] {
            for n in [2, 10, u64::MAX] {
                let name = alternate_name(profile, n);
                assert!(check_name(&name).is_ok(), "{name}");
            }
        }
    }

    #[test]
    fn an_end_is_named_by_what_is_known() {
        let end = |code, signal| Ended { code, signal };
        let tail = |l: &[&str]| l.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        let why = |e, starting, t: &[&str]| why_ended(e, starting, None, &tail(t));
        assert_eq!(
            why(end(Some(1), None), true, &["error: bad.gguf is not a GGUF file", "bye"]),
            (Code::ExitedAtStart, "error: bad.gguf is not a GGUF file".into())
        );
        assert_eq!(why(end(Some(1), None), true, &["error: cannot bind 127.0.0.1:1: in use"]).0, Code::PortInUse);
        assert_eq!(why(end(Some(0), None), true, &[]).0, Code::ExitedAtStart, "Runner ends with 0 in more than one such case");
        assert_eq!(why(end(Some(0), None), false, &["error: an old one"]).0, Code::Exited);
        assert_eq!(why(end(Some(3), None), false, &[]).0, Code::GpuFailed);
        assert_eq!(why(end(None, Some(4)), true, &[]).0, Code::CpuUnsupported);
        assert_eq!(why(end(None, Some(9)), false, &[]).0, Code::Killed);
    }

    /// A supervisor in a folder of its own, and an instance `a` that serves, as far as it knows. The process is a
    /// `sleep`, and nobody asks it anything: the test says what was seen.
    struct Bench {
        me: Arc<Supervisor>,
        at: usize,
        pid: u32,
        _dir: tempfile::TempDir,
    }

    impl Bench {
        fn new() -> Self {
            Self::with(Limits::default())
        }
        fn with(limits: Limits) -> Self {
            let dir = tempfile::tempdir().unwrap();
            let paths = Paths { runner: dir.path().join("runner"), run: dir.path().join("run") };
            paths.prepare().unwrap();
            let none = Source { base: "http://127.0.0.1:9".into(), repository: "owner/runner".into(), digests: Default::default() };
            let outside = Outside { runner: none, around: Env::new(), memory: MemoryProbe::none() };
            let me = Supervisor::new(paths, "/no/program".into(), limits, outside);
            let child = process::spawn(process::bare("sleep").arg("60")).unwrap();
            let pid = child.id();
            let mut i = Inst::new("i-1".into(), "a", StartedBy::Cli);
            (i.p.state, i.p.pid, i.child) = (State::Serving, Some(pid), Some(child));
            i.p.active_requests = Some(1);
            let at = me.lock().instances.add(i);
            Self { me, at, pid, _dir: dir }
        }
        fn drain(&self, limit: Duration) -> String {
            let op = self.me.stop(Kind::Stop, "a", false, Some(limit)).unwrap().operation_id;
            while self.me.lock().instances[self.at].p.state != State::Draining {
                std::thread::sleep(Duration::from_millis(1));
            }
            op
        }
        /// Profile `b` can be started: with a Runner that only sleeps, and writes down its pid in the file given.
        fn startable(&self) -> PathBuf {
            use std::os::unix::fs::PermissionsExt;
            let dir = self._dir.path();
            let (runner, model, pids) = (self.me.paths.versions().join("1.25.1/runner"), dir.join("m.gguf"), dir.join("pids"));
            std::fs::create_dir_all(runner.parent().unwrap()).unwrap();
            std::fs::create_dir_all(self.me.paths.profiles()).unwrap();
            let script =
                format!("#!/bin/sh\n[ \"$1\" = --version ] && echo runner 1.25.1 && exit\necho $$ >> {}\nexec sleep 60\n", pids.display());
            std::fs::write(&runner, script).unwrap();
            std::fs::set_permissions(&runner, std::fs::Permissions::from_mode(0o755)).unwrap();
            std::fs::write(&model, "").unwrap();
            let profile = json!({"schema": "dojo.runner.profile.v1", "profile_id": "b", "model": {"path": model}, "server": {}});
            std::fs::write(self.me.paths.profiles().join("b.json"), profile.to_string()).unwrap();
            pids
        }
        /// `a` is the app's, which is here. A turn runs at it.
        fn of_the_app(&self) {
            self.me.desktop_came();
            self.me.lock().instances[self.at].belongs_to(StartedBy::Desktop);
        }
        fn state(&self) -> State {
            self.me.lock().instances[self.at].p.state
        }
        fn within_5_s(&self, what: &str, mut is: impl FnMut() -> bool) {
            let end = Instant::now() + Duration::from_secs(5);
            while !is() {
                assert!(Instant::now() < end, "{what}: {:?}", self.me.lock().operations.iter().map(|o| &o.p).collect::<Vec<_>>());
                std::thread::sleep(Duration::from_millis(2));
            }
        }
        fn phase(&self, op: &str) -> Phase {
            self.me.operation(op, false).unwrap().phase
        }
        /// What the keeper does with a process that ends.
        fn collect(&self) -> std::thread::JoinHandle<()> {
            let (me, at, pid) = (self.me.clone(), self.at, self.pid);
            std::thread::spawn(move || me.keep(at, 9, pid))
        }
    }

    #[test]
    fn an_expired_desktop_grace_counts_before_the_next_housekeeping_poll() {
        let b = Bench::with(Limits { desktop_grace: Duration::ZERO, drain_timeout_default: Duration::ZERO, ..Limits::default() });
        b.of_the_app();
        // Keep the lock across both deadlines. The waiting stop runs before housekeeping.
        let mut st = b.me.lock();
        let target = st.instances[b.at].p.instance_id.clone();
        let op = b.me.enlist(&mut st, Kind::Stop, target, false).operation_id;
        st.instances[b.at].p.operation_id = Some(op.clone());
        st.op(&op).unwrap().asked = Some(Wait { since: Instant::now(), limit: Duration::ZERO });
        let app = st.desktop.as_mut().unwrap();
        app.connections = 0;
        app.gone = Some(Instant::now());
        let mut st = b.me.drain(st, b.at, &op).expect("a lost window joined the stop");
        assert!(st.op(&op).unwrap().lost.is_some());
        assert_eq!(st.instances[b.at].p.operation_id.as_deref(), Some(op.as_str()));
        st.settle(&op);
    }

    impl Drop for Bench {
        fn drop(&mut self) {
            if let Some(mut c) = self.me.lock().instances[self.at].child.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
            self.me.end();
        }
    }

    #[test]
    fn what_ended_it_is_what_is_known_to_have() {
        let end = |code, signal| Some(Ended { code, signal });
        assert_eq!(ended_by(end(None, Some(9)), true), EndedBy::Sigkill);
        assert_eq!(ended_by(None, true), EndedBy::Sigkill);
        assert_eq!(ended_by(end(Some(0), None), true), EndedBy::Itself, "the kill came too late");
        assert_eq!(ended_by(end(Some(143), None), true), EndedBy::RunnerLimit);
        assert_eq!(ended_by(end(None, Some(9)), false), EndedBy::Itself, "that was somebody else's");
    }

    #[test]
    fn a_look_that_fails_is_no_end() {
        let failed = || Err(std::io::Error::other("interrupted"));
        assert!(what_became(failed(), || true).is_none());
        assert!(what_became(failed(), || false).is_some());
        assert!(what_became(Ok(None), || false).is_none());
    }

    /// Its disk or its driver does not answer, and the system cannot end it. Here nobody collects it, which looks
    /// the same.
    #[test]
    fn a_server_that_cannot_be_ended_holds_nobody_up() {
        let l = Limits { stop_kill_after: Duration::from_millis(200), killed_wait: Duration::from_millis(300), ..Limits::default() };
        let b = Bench::with(l);
        let within = |what: &str, f: Box<dyn FnOnce() + Send>| {
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                f();
                tx.send(())
            });
            rx.recv_timeout(Duration::from_secs(5)).unwrap_or_else(|_| panic!("{what} does not end"));
        };
        let op = b.me.stop(Kind::Stop, "a", true, None).unwrap().operation_id;
        let me = b.me.clone();
        within("the stop", Box::new(move || drop(me.operation(&op, true))));
        let o = b.me.lock().operations.iter().last().unwrap().p.clone();
        assert!(o.phase == Phase::Failed && o.error.as_ref().unwrap().message.contains("after SIGKILL"), "{o:?}");
        assert_eq!(b.me.lock().instances[b.at].p.pid, Some(b.pid), "it is still listed");
        let me = b.me.clone();
        within("the shutdown", Box::new(move || me.shutdown(true).unwrap()));
    }

    /// The same when it was started a moment ago and its pid cannot be written down.
    #[test]
    fn a_start_that_cannot_be_recorded_nor_ended_holds_nobody_up() {
        let b = Bench::with(Limits { killed_wait: Duration::from_millis(300), ..Limits::default() });
        b.me.lock().instances[b.at].p.state = State::Starting;
        // Nobody collects it, which looks like one that the system cannot end.
        let (me, at) = (b.me.clone(), b.at);
        let (tx, rx) = std::sync::mpsc::channel();
        std::thread::spawn(move || tx.send(me.not_recorded(me.lock(), at, "op-0", std::io::Error::other("full"))));
        let e = rx.recv_timeout(Duration::from_secs(5)).expect("it does not end");
        assert!(e.message.contains("full") && e.message.contains("after SIGKILL") && e.message.contains("is there still"), "{e}");
        let st = b.me.lock();
        assert!(st.instances[at].stuck && st.instances[at].p.pid == Some(b.pid) && !st.at_work());
        drop(st);
        assert!(std::fs::read_to_string(b.me.paths.logs().join("events.jsonl")).unwrap().contains("not_ended"));
    }

    /// The whole way of it. What is known of a process that is still there is all that anybody can find it by: it
    /// stays, here and in the next record that can be written, until the process is seen to be gone.
    #[test]
    fn a_start_that_cannot_be_ended_is_still_known_by_its_process() {
        use std::sync::atomic::Ordering::SeqCst;
        let b = Bench::with(Limits { killed_wait: Duration::from_millis(200), ..Limits::default() });
        b.startable();
        b.me.blind.store(true, SeqCst);
        let there = || {
            let st = b.me.lock();
            let i = st.instances.iter().find(|i| i.p.name == "b" && i.running())?;
            Some((i.p.state, i.p.pid, i.process_start.clone(), i.p.port, i.p.failure.as_ref().map(|f| f.message.clone())))
        };
        for n in 0.. {
            *b.me.saves_left.lock().unwrap() = n;
            if let Ok(op) = b.me.start("b", Some("b"), None, StartedBy::Cli) {
                b.within_5_s("the start ends", || b.phase(&op.operation_id) == Phase::Failed);
            }
            if there().is_some() {
                break;
            }
        }
        let (state, pid, start, port, why) = there().unwrap();
        let child = b.me.lock().instances.iter().find_map(|i| i.child.as_ref().filter(|_| i.p.name == "b").map(Child::id));
        assert!(child.is_some() && pid == child && start.is_some() && port.is_some(), "{pid:?} {child:?} {start:?} {port:?}");
        assert!(state == State::Failed && why.as_ref().unwrap().contains("is there still"), "{state:?} {why:?}");
        // The disk has room again. Whoever comes after this supervisor finds it.
        *b.me.saves_left.lock().unwrap() = u32::MAX;
        b.me.save(&b.me.lock()).unwrap();
        let r: Records = serde_json::from_str(&std::fs::read_to_string(b.me.paths.managed()).unwrap()).unwrap();
        let r = r.instances.into_iter().find(|r| r.name == "b").unwrap();
        assert_eq!((r.pid, r.process_start, r.port), (pid, start, port));
        let e = b.me.start("b", Some("b"), None, StartedBy::Cli).unwrap_err();
        assert!(e.code == Code::Busy && e.message.contains("there still"), "it does not serve, so it is not as asked: {e}");
        // It ends after all.
        b.me.blind.store(false, SeqCst);
        b.within_5_s("it is seen", || there().is_none());
        b.within_5_s("nothing is said of it any more", || {
            let st = b.me.lock();
            let i = st.instances.iter().find(|i| i.p.name == "b").unwrap();
            (i.p.pid, i.p.port, &i.process_start) == (None, None, &None)
        });
    }

    /// An orphan without a handle can only be signalled by its number. Whoever looks at the status can see that.
    #[test]
    fn an_orphan_that_is_only_known_by_its_number_is_shown_as_such() {
        let b = Bench::new();
        let warnings = || b.me.instances().unwrap()[0].warnings.clone();
        assert_eq!(warnings(), [""; 0], "a child keeps its number until it is collected");
        let mut child = b.me.lock().instances[b.at].child.take().unwrap();
        process::tests::NO_HANDLES.set(true);
        let held = Held::new(b.pid, process::start_time(b.pid), "/no/matter".into());
        b.me.lock().instances[b.at].orphan = Some(held.clone());
        assert_eq!(warnings(), ["no_process_handle"]);
        process::tests::NO_HANDLES.set(false);
        held.seen();
        let now: &[&str] = if cfg!(target_os = "linux") { &[] } else { &["no_process_handle"] };
        assert_eq!(warnings(), now, "it is asked for again");
        b.me.lock().instances[b.at].orphan = None;
        child.kill().unwrap();
        child.wait().unwrap();
    }

    /// The signal itself is refused. Then the answer says that, and not that a SIGKILL did nothing.
    #[test]
    fn a_signal_that_cannot_be_sent_is_what_the_answer_says() {
        let short = Duration::from_millis(100);
        let b = Bench::with(Limits { stop_kill_after: short, killed_wait: short, ..Limits::default() });
        let mut child = {
            let mut st = b.me.lock();
            let i = &mut st.instances[b.at];
            let child = i.child.take().unwrap();
            i.orphan = Some(Held::refused());
            child
        };
        let op = b.me.stop(Kind::Stop, "a", true, None).unwrap().operation_id;
        let e = b.me.operation(&op, true).unwrap().error.unwrap();
        assert!(e.message.contains("could not be sent"), "{e}");
        child.kill().unwrap();
        child.wait().unwrap();
        b.me.lock().instances[b.at].orphan = None;
    }

    /// A restart is taken back before its turn comes, or just after it. Either way the server goes on.
    #[test]
    fn a_restart_at_once_that_is_taken_back_stops_nothing() {
        // At another moment each time, from at once to well after it has begun.
        for n in 0..60 {
            let b = Bench::new();
            let op = b.me.stop(Kind::Restart, "a", true, None).unwrap().operation_id;
            let asked = Instant::now();
            while asked.elapsed() < Duration::from_micros(25) * n {
                std::hint::spin_loop();
            }
            let p = b.me.cancel(&op).unwrap();
            let in_time = matches!(p.phase, Phase::Queued);
            std::thread::sleep(Duration::from_millis(20));
            assert_eq!(b.me.lock().instances[b.at].stop_asked, !in_time, "{p:?}");
        }
    }

    /// The disk fills up at each moment of a start in turn. No server is left that the records do not know.
    #[test]
    fn a_start_that_cannot_be_recorded_leaves_no_process() {
        let b = Bench::new();
        let pids = b.startable();
        let mut after_a_start = 0;
        for n in 0.. {
            *b.me.saves_left.lock().unwrap() = n;
            let Ok(op) = b.me.start("b", Some("b"), None, StartedBy::Cli) else { continue };
            let over = loop {
                let o = b.me.operation(&op.operation_id, false).unwrap();
                if o.phase == Phase::Failed {
                    break true;
                }
                // Every write that a start needs has been done, and it loads.
                if o.phase == Phase::Loading && b.me.lock().instances.iter().any(|i| i.process_start.is_some() && i.p.name == "b") {
                    std::thread::sleep(Duration::from_millis(300));
                    if b.me.operation(&op.operation_id, false).unwrap().phase == Phase::Loading {
                        break false;
                    }
                }
                std::thread::sleep(Duration::from_millis(5));
            };
            *b.me.saves_left.lock().unwrap() = u32::MAX;
            if !over {
                let op = b.me.stop(Kind::Stop, "b", true, None).unwrap();
                b.me.operation(&op.operation_id, true).unwrap();
                break;
            }
            let st = b.me.lock();
            let i = st.instances.iter().find(|i| i.p.name == "b");
            assert!(i.is_none_or(|i| !i.running()), "after {n} writes");
            after_a_start += i.is_some_and(|i| i.ended.is_some()) as u32;
        }
        assert!(after_a_start > 0, "none of them failed with a process there");
        for pid in std::fs::read_to_string(&pids).unwrap_or_default().lines() {
            assert!(!process::alive(pid.parse().unwrap()), "{pid} is left");
        }
    }

    /// Another process that answers at a port as a Runner does, with so many turns running.
    fn stranger(turns: u32) -> u16 {
        use std::io::{Read, Write};
        let l = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let port = l.local_addr().unwrap().port();
        std::thread::spawn(move || {
            for mut s in l.incoming().flatten() {
                let mut head = [0; 2048];
                let n = s.read(&mut head).unwrap_or(0);
                let body = if head[..n].starts_with(b"GET /health") {
                    json!({"status": "ok", "active_requests": turns, "load_generation": 7, "resident": "theirs.gguf"})
                } else {
                    json!({"object": "runner.capabilities", "version": "9.9.9", "pid": 1, "resident": "theirs.gguf", "slots": 1, "context": 1})
                }
                .to_string();
                let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            }
        });
        port
    }

    /// An orphan has lost its port, and whoever has it now is always busy. Those are not the orphan's turns.
    #[test]
    fn an_orphan_is_not_kept_by_the_turns_of_another() {
        let b = Bench::new();
        let mut child = {
            let mut st = b.me.lock();
            let i = &mut st.instances[b.at];
            let child = i.child.take().unwrap();
            i.orphan = Some(Held::new(b.pid, process::start_time(b.pid), process::tests::program_of(b.pid)));
            i.p.port = Some(stranger(1));
            child
        };
        let began = Instant::now();
        let op = b.me.stop(Kind::Stop, "a", false, Some(Duration::from_secs(8))).unwrap().operation_id;
        let reaper = std::thread::spawn(move || child.wait());
        let o = b.me.operation(&op, true).unwrap();
        assert!(o.phase == Phase::Done && began.elapsed() < Duration::from_secs(5), "{o:?}");
        reaper.join().unwrap().unwrap();
    }

    /// Something else answers at the port of a server that served. What it says is not taken for the server's.
    #[test]
    fn what_another_process_says_is_not_the_servers() {
        let b = Bench::new();
        let port = stranger(0);
        let (me, at, pid) = (b.me.clone(), b.at, b.pid);
        let keeper = std::thread::spawn(move || me.keep(at, port, pid));
        let seen = || b.me.lock().instances[b.at].p.clone();
        let end = Instant::now() + Duration::from_secs(20);
        while seen().warnings.is_empty() && Instant::now() < end {
            std::thread::sleep(Duration::from_millis(50));
        }
        let i = seen();
        let _ = b.me.lock().instances[b.at].signal(Signal::SIGKILL);
        keeper.join().unwrap();
        assert_eq!((i.runner_version, i.resident_model, i.warnings), (None, None, vec!["not_answering".to_string()]));
    }

    /// The last turn ends and somebody takes the stop back, and the thread that waits sees both at once. Whoever
    /// was told that it is taken back has a server that goes on.
    #[test]
    fn a_drain_that_is_taken_back_stops_nothing_though_the_last_turn_has_ended() {
        let b = Bench::new();
        let op = b.drain(Duration::from_secs(60));
        {
            let mut st = b.me.lock();
            let i = &mut st.instances[b.at];
            (i.p.active_requests, i.fresh) = (Some(0), Some(Instant::now()));
            st.op(&op).unwrap().cancel = true;
            b.me.changed.notify_all();
        }
        std::thread::sleep(Duration::from_millis(300));
        assert!(process::alive(b.pid));
        assert_eq!(b.me.operation(&op, false).unwrap().phase, Phase::Cancelled);
        assert_eq!(b.me.lock().instances[b.at].p.state, State::Serving);
    }

    /// It was taken back before its thread had begun.
    #[test]
    fn a_restart_that_is_cancelled_before_its_turn_stops_nothing() {
        let b = Bench::new();
        let id = {
            let mut st = b.me.lock();
            let id = b.me.stop_at(&mut st, b.at, Kind::Restart, true, None, false).unwrap().operation_id;
            st.op(&id).unwrap().cancel = true;
            id
        };
        assert_eq!(b.me.operation(&id, true).unwrap().phase, Phase::Cancelled);
        assert!(process::alive(b.pid) && !b.me.lock().instances[b.at].stop_asked);
    }

    /// The app is lost while a restart waits for a turn. The stop that follows takes the restart's place, and the
    /// restart ends after that. What it says then is of itself: the stop can still be taken back.
    #[test]
    fn a_restart_that_was_overtaken_leaves_the_stop_as_it_is() {
        for the_app_returns in [true, false] {
            let b = Bench::new();
            b.of_the_app();
            let restart = b.me.stop(Kind::Restart, "a", false, None).unwrap().operation_id;
            b.within_5_s("it waits", || b.state() == State::Draining);
            let stop = b.me.stop_desktop_instances(&mut b.me.lock(), true).remove(0).operation_id;
            b.within_5_s("the stop has its turn", || b.phase(&restart) == Phase::Cancelled && b.phase(&stop) == Phase::Draining);
            // A connection that ended in between tells the same loss again. It does not begin a new wait.
            let since = || b.me.lock().op(&stop).unwrap().lost.unwrap().since;
            let first = since();
            b.me.stop_desktop_instances(&mut b.me.lock(), true);
            assert_eq!(since(), first);
            if the_app_returns {
                b.me.desktop_came();
            } else {
                b.me.cancel(&stop).unwrap();
            }
            b.within_5_s("it is taken back", || b.phase(&stop) == Phase::Cancelled);
            assert!(process::alive(b.pid) && b.state() == State::Serving);
            let by = b.me.lock().instances[b.at].p.started_by;
            assert_eq!(by, if the_app_returns { StartedBy::Desktop } else { StartedBy::Cli });
        }
    }

    /// The same when the app is back before the stop has begun.
    #[test]
    fn an_app_that_returns_at_once_takes_back_a_stop_that_has_not_begun() {
        let b = Bench::new();
        b.of_the_app();
        let restart = b.me.stop(Kind::Restart, "a", false, None).unwrap().operation_id;
        b.within_5_s("it waits", || b.state() == State::Draining);
        let stop = {
            let mut st = b.me.lock();
            let stop = b.me.stop_desktop_instances(&mut st, true).remove(0).operation_id;
            // The restart has ended its wait, and the stop's thread has not looked yet.
            assert!(st.op(&restart).unwrap().cancel);
            st.settle(&restart);
            assert!(!st.op(&stop).unwrap().settled);
            stop
        };
        b.me.desktop_came();
        b.within_5_s("it is taken back", || b.phase(&stop) == Phase::Cancelled);
        assert!(process::alive(b.pid) && b.state() == State::Serving);
    }

    /// A stop is taken back, and the next one comes before the first has ended its wait.
    #[test]
    fn a_stop_after_one_that_was_taken_back_can_be_taken_back_too() {
        let b = Bench::new();
        let first = b.drain(Duration::from_secs(60));
        let second = {
            let mut st = b.me.lock();
            st.op(&first).unwrap().cancel = true;
            b.me.stop_at(&mut st, b.at, Kind::Stop, false, None, false).unwrap().operation_id
        };
        b.within_5_s("the second has its turn", || b.phase(&first) == Phase::Cancelled && b.phase(&second) == Phase::Draining);
        b.me.cancel(&second).unwrap();
        b.within_5_s("it is taken back", || b.phase(&second) == Phase::Cancelled);
        assert!(process::alive(b.pid) && b.state() == State::Serving);
    }

    /// The process ends, or gives its first answer, while the stop that came last still waits for its turn.
    #[test]
    fn what_happens_to_the_process_settles_only_an_operation_that_is_at_work_on_it() {
        for ends in [true, false] {
            let b = Bench::new();
            let (first, second) = {
                let mut st = b.me.lock();
                let first = b.me.enlist(&mut st, Kind::Start, "i-1".into(), false).operation_id;
                st.instances[b.at].p.operation_id = Some(first.clone());
                st.phase(&first, Phase::Loading);
                (first, b.me.stop_at(&mut st, b.at, Kind::Stop, true, None, false).unwrap().operation_id)
            };
            if ends {
                let mut child = b.me.lock().instances[b.at].child.take().unwrap();
                child.kill().unwrap();
                child.wait().unwrap();
                b.me.finish(b.at, Ended { code: None, signal: Some(9) });
            } else {
                b.me.lock().instances[b.at].p.state = State::Starting;
                let h = Health {
                    ok: true,
                    resident: Resident::NotSaid,
                    loading: false,
                    load_generation: None,
                    active_requests: Some(0),
                    rss_bytes: None,
                    phys_footprint_bytes: None,
                };
                b.me.apply(
                    b.at,
                    Instant::now(),
                    Ok(h),
                    Some(Capabilities { pid: None, version: None, resident: None, slots: None, context: None }),
                );
            }
            assert!(!b.me.lock().op(&second).unwrap().settled, "{ends}");
            let keeper = (!ends).then(|| b.collect());
            b.me.close(&mut b.me.lock(), &first, Err(cancelled()));
            let o = b.me.operation(&second, true).unwrap();
            assert_eq!((o.phase, o.ended_by), (Phase::Done, Some(if ends { EndedBy::AlreadyStopped } else { EndedBy::Itself })));
            keeper.into_iter().for_each(|k| k.join().unwrap());
        }
    }

    /// `stop --now` in the moment in which the wait ends without success.
    #[test]
    fn now_wins_over_the_end_of_the_wait() {
        let b = Bench::new();
        let op = b.drain(Duration::from_millis(400));
        let keeper = {
            let mut st = b.me.lock();
            std::thread::sleep(Duration::from_millis(500));
            st.op(&op).unwrap().now = true;
            drop(st);
            b.collect()
        };
        let o = b.me.operation(&op, true).unwrap();
        assert_eq!((o.phase, o.ended_by), (Phase::Done, Some(EndedBy::Itself)), "{:?}", o.error);
        keeper.join().unwrap();
    }

    /// A stop has given up and is not over yet. A shutdown in that moment must not count on it.
    #[test]
    fn a_shutdown_does_not_join_a_stop_that_has_given_up() {
        let b = Bench::new();
        let keeper = b.collect();
        let op = {
            let mut st = b.me.lock();
            let op = b.me.enlist(&mut st, Kind::Stop, "i-1".into(), false).operation_id;
            st.instances[b.at].p.operation_id = Some(op.clone());
            st.settle(&op);
            op
        };
        let (me, at) = (b.me.clone(), b.at);
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(200));
            let mut st = me.lock();
            if st.instances[at].p.operation_id.as_ref() == Some(&op) {
                st.instances[at].p.operation_id = None;
            }
            me.close(&mut st, &op, Err(cancelled()));
        });
        let (me, (tx, rx)) = (b.me.clone(), std::sync::mpsc::channel());
        std::thread::spawn(move || tx.send(me.shutdown(true)));
        assert!(rx.recv_timeout(Duration::from_secs(5)).expect("it ends").is_ok());
        assert!(!process::alive(b.pid));
        keeper.join().unwrap();
    }

    #[test]
    fn an_attached_address_is_on_this_machine() {
        assert_eq!(parse_url("http://localhost:8080/").unwrap().to_string(), "127.0.0.1:8080");
        assert_eq!(parse_url("http://[::1]:8080").unwrap().to_string(), "[::1]:8080");
        for bad in ["https://127.0.0.1:1", "http://127.0.0.1", "http://127.example.com:80", "http://127.0.0.1:80/v1", "127.0.0.1:80"] {
            assert_eq!(parse_url(bad).unwrap_err().code, Code::InvalidRequest, "{bad}");
        }
    }

    #[test]
    fn a_child_that_starts_does_not_make_a_port_look_taken() {
        use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};
        let port = 20_900 + (std::process::id() % 99) as u16;
        let (over, children) = (AtomicBool::new(false), AtomicU32::new(0));
        std::thread::scope(|s| {
            for _ in 0..4 {
                s.spawn(|| {
                    while !over.load(Relaxed) {
                        process::spawn(process::bare("true").stdout(Stdio::null())).unwrap().wait().unwrap();
                        children.fetch_add(1, Relaxed);
                    }
                });
            }
            let until = Instant::now() + Duration::from_secs(1);
            let mut claims = 0;
            while Instant::now() < until && Port::claim_this(port).is_some() {
                claims += 1;
            }
            over.store(true, Relaxed);
            let children = children.load(Relaxed);
            assert!(Instant::now() >= until, "claim {claims} failed, while {children} children were started");
            assert!(claims > 10 && children > 10, "both had their turns: {claims} claims, {children} children");
            eprintln!("{claims} claims beside {children} children");
        });
    }

    #[test]
    fn a_port_is_given_once_and_not_while_a_server_has_it() {
        // Below the ports the system hands out, so that no test beside this one is given it.
        let port = 20_000 + (std::process::id() % 900) as u16;
        let first = Port::claim(port).unwrap();
        assert!(Port::claim(port).is_none());
        assert!(port_free(port), "Runner can bind it all the same");
        drop(first);
        let server = TcpListener::bind((Ipv4Addr::LOCALHOST, port)).unwrap();
        assert!(Port::claim_this(port).is_none());
        drop(server);
        assert!(Port::claim_this(port).is_some());
    }
}
