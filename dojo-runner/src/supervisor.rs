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
    #[cfg(target_os = "macos")]
    if let crate::telemetry::FieldReading::Estimated(bytes) = crate::telemetry::mac_memory(Duration::from_secs(2)).1 {
        r.ram_available_bytes = Some(bytes);
    }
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
    /// How live computer and GPU telemetry are read while watched or asked for.
    pub host: crate::telemetry::HostProbe,
    /// Where models come from.
    pub hub: crate::hub::Hub,
}

impl Outside {
    pub fn real() -> Self {
        // The socket tests run this binary in a guarded test home. They must use
        // the same stand-in as the in-process tests, even on a machine with a GPU.
        let in_test = std::env::var_os("DOJO_RUNNER_TEST").is_some();
        let memory = if in_test { MemoryProbe::none() } else { MemoryProbe::real() };
        let host = if in_test { crate::telemetry::HostProbe::none() } else { crate::telemetry::HostProbe::real() };
        Self { runner: Source::shipped(), around: std::env::vars_os().collect(), memory, host, hub: crate::hub::Hub::real() }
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
    /// The local override as it was last read, for status and the watch.
    local_seen: crate::local::Cache,
    events: Events,
    /// Held while the earlier Runner is copied in: one copy at a time.
    adopting: Mutex<()>,
    /// The earlier Runner as it was last read, and what the file looked like then.
    earlier_seen: Mutex<Option<(String, Option<releases::Earlier>)>>,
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

#[derive(Debug, Clone, PartialEq, Eq)]
enum PaneTarget {
    Instance(String),
    Endpoint(String),
}

#[derive(Debug, Clone)]
struct PaneRecord {
    conn_id: u64,
    pane_id: String,
    pane_name: String,
    _harness: crate::roles::Harness,
    role: crate::roles::Role,
    target: PaneTarget,
    busy: bool,
}

#[derive(Default)]
struct EndpointTelemetry {
    load_generation: Option<u64>,
    pid: Option<u32>,
    tool_protocol: Option<String>,
    caps_at: Option<String>,
    health_at: Option<String>,
    active_requests: Option<u64>,
    busy_slots: Option<u64>,
    live_slots: Vec<probe::LiveSlot>,
    footprint_bytes: Option<u64>,
    missed: u32,
    condition_code: String,
    condition_since: String,
    open_requests: VecDeque<crate::telemetry::OpenRequestRecord>,
    turns: VecDeque<(u64, crate::telemetry::TurnView)>,
    events: VecDeque<(u64, crate::telemetry::ReliabilityEventView)>,
    recent_turn_summaries: VecDeque<crate::telemetry::TurnDecodeSummary>,
}

#[derive(Default)]
struct HostFlight {
    next_gen: u64,
    done_any_gen: u64,
    done_full_gen: u64,
    in_flight: Option<(u64, bool)>,
}

#[derive(Default)]
struct St {
    roles: crate::roles::Stored,
    // Window connection -> stable instance id -> pane names in running turns.
    activity: BTreeMap<u64, BTreeMap<String, Vec<String>>>,
    instances: Instances,
    endpoints: Vec<Endpoint>,
    endpoint_telemetry: BTreeMap<String, EndpointTelemetry>,
    panes: BTreeMap<String, PaneRecord>,
    operations: VecDeque<Op>,
    machine_tracker: crate::telemetry::MachineTracker,
    host_flight: HostFlight,
    telemetry_watchers: usize,
    machine_watchers: usize,
    record_seq: u64,
    ids: u64,
    clients: usize,
    detached: usize,
    /// The app, while it is here or may come back.
    desktop: Option<Desktop>,
    idle_since: Option<Instant>,
    /// No new work is taken.
    closing: bool,
    over: bool,
    /// A role switch that runs, and what it holds.
    switching: Option<Switching>,
    /// The fetches that every part's digest checked, the last few, for the starts after them.
    fetches: VecDeque<Fetched>,
}

/// A fetch at a start that every part's digest checked: what it was held to, what it found, and each part's identity
/// and timestamps just after it. A later start of the same uses it while every part is as it was then, so
/// that Runner does not list the Hub and read every part again at each start. Nothing here reads a part.
#[derive(Clone)]
struct Fetched {
    pin: (String, String, Vec<String>),
    result: Value,
    stamps: Vec<crate::local::FileStamp>,
}

impl Fetched {
    fn changed() -> ApiError {
        ApiError::new(Code::ModelChanged, "a downloaded file changed before Runner started. Check the fit again").with("fetched", true)
    }

    fn stamps_of(result: &Value) -> Option<Vec<crate::local::FileStamp>> {
        let files = result["files"].as_array().filter(|f| !f.is_empty())?;
        files
            .iter()
            .map(|f| {
                let path = PathBuf::from(f["path"].as_str()?);
                let m = path.symlink_metadata().ok()?;
                (m.is_file() && m.len() == f["size_bytes"].as_u64()?).then(|| crate::local::file_stamp(m))
            })
            .collect()
    }
    fn as_it_was(&self) -> bool {
        Self::stamps_of(&self.result).is_some_and(|now| now == self.stamps)
    }
}

/// What a role switch holds while it runs: its instances, against every request but its own, and the old one's
/// port, for a restore.
struct Switching {
    profile_id: String,
    op: String,
    role: crate::roles::Role,
    by: StartedBy,
    old: Option<String>,
    new_name: String,
    new_instance: Option<String>,
    /// The old one's stop has begun. From here on the switch is not taken back.
    past_stop: bool,
    port: Option<Port>,
    /// Its own operations: a stop, a start, a restore. They are the switch's to end, not anybody else's.
    children: Vec<String>,
}

/// What `role.switch` is asked: the role, the profile to switch it to, and what the asker saw.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SwitchAsk {
    pub role: crate::roles::Role,
    pub profile_id: String,
    #[serde(default)]
    pub base_revision: Option<u64>,
    /// The role's server as it was shown: a switch does not stop another one.
    #[serde(default)]
    pub instance_id: Option<String>,
    /// The profile's revision as it was shown: a switch does not start a changed profile.
    #[serde(default)]
    pub profile_revision: Option<u64>,
    /// When the role's server was started, as it was shown: a restart keeps an instance's id, not its process.
    #[serde(default)]
    pub previous_started_at: Option<String>,
}

/// What a switch is held to from its request to its end.
struct SwitchPlan {
    role: crate::roles::Role,
    by: StartedBy,
    new: Profile,
    new_name: String,
    old: Option<OldServer>,
    roles_revision: u64,
}

/// The role's server when the switch was asked, with the profile it runs.
struct OldServer {
    instance_id: String,
    profile: Profile,
    port: Option<u16>,
    /// Its process: when it was started, and its number. Another process of the same instance is not it.
    started_at: Option<String>,
    pid: Option<u32>,
    /// Whose it was, and whose it is again after a restore.
    started_by: StartedBy,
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
    /// It stops an app's server that no role and no pane uses any more: what keeps it is looked at again until its
    /// first signal, and a person who takes it back keeps the server.
    retirement: Option<Wait>,
    /// What a pull is held to: the revision, and the files when they were given.
    pinned: Option<(String, Option<Vec<String>>)>,
    /// A pull: how many starts wait for it, and whether only starts asked for it. Such a one is taken back when the
    /// last start that waits for it is.
    waiters: usize,
    for_starts: bool,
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
    last_health_at: Option<String>,
    last_caps_at: Option<String>,
    tool_protocol: Option<String>,
    last_busy_slots: Option<u64>,
    live_slots: Vec<probe::LiveSlot>,
    model_size_bytes: Option<u64>,
    placement_layers: Option<(u64, u64)>,
    /// What the last start chose for a context of `auto`.
    chosen: Option<crate::fit::Chosen>,
    /// What the last start fetched, when its file was not here.
    fetched: Option<Value>,
    condition_code: String,
    condition_since: String,
    idle_unload_release: Option<crate::telemetry::MemoryReleaseView>,
    loaded_before_unload: Option<(String, Option<u64>, Option<u64>)>,
    open_requests: VecDeque<crate::telemetry::OpenRequestRecord>,
    turns: VecDeque<(u64, crate::telemetry::TurnView)>,
    events: VecDeque<(u64, crate::telemetry::ReliabilityEventView)>,
    recent_turn_summaries: VecDeque<crate::telemetry::TurnDecodeSummary>,
    busy_panes: Vec<String>,
    resume_port: Option<u16>,
    /// It serves the local override for Primary, and the digest of the text it was started with.
    serves_local: bool,
    local_digest: Option<String>,
    /// A role change left it with no role (`displaced_since` in its object says when), and since when all else that
    /// keeps it has been gone too: no pane, no turn, the app here and not in its grace.
    displaced: Option<Instant>,
    quiet_since: Option<Instant>,
    /// What the load runs with, for one process and one load.
    effective: Option<Effective>,
}

/// What Runner says a load runs with, tied to the process (its number and when it was started) and the load
/// (`load_generation`): an answer for anything else is not kept.
#[derive(Debug, Clone)]
struct Effective {
    pid: u32,
    started_at: Option<String>,
    generation: Option<u64>,
    /// From `/v1/capabilities`, read by the keeper as it is.
    caps: Value,
    /// From `/v1/runner/provenance`, asked once for this load on a thread of its own.
    prov: Prov,
    asked: bool,
}

#[derive(Debug, Clone)]
enum Prov {
    Pending,
    Done(Value),
    Failed,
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
    /// Started for Primary from the local override: what may be shown of it, never the values of its variables
    /// or its private arguments.
    #[serde(default)]
    serves_local: bool,
    #[serde(default)]
    local_digest: Option<String>,
    #[serde(default)]
    local_override: Option<Value>,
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

/// The source requested before a start has read the model or claimed a port.
enum StartSource<'a> {
    /// With no name, reuse the instance's profile.
    Profile(Option<&'a str>),
    /// A role switch must launch the exact profile it chose, including when restoring the old server.
    Bound(&'a Profile),
    /// Keep the role's profile alongside the override, which is read at launch.
    Local(Option<String>),
}

/// What a launch serves: a profile, or the local override for Primary.
enum Serves {
    Profile(Box<Profile>),
    Local(crate::local::Override),
}

impl Inst {
    fn new(id: String, name: &str, by: StartedBy) -> Self {
        let ts = now();
        Self {
            p: Instance {
                instance_id: id,
                name: name.into(),
                origin: "managed".into(),
                started_by: by,
                owner_change: None,
                state: State::Stopped,
                state_since: ts.clone(),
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
                local_override: None,
                busy_panes: vec![],
                bound_panes: vec![],
                displaced_since: None,
                asked: None,
                effective: None,
                differences: vec![],
                artifact: None,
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
            last_health_at: None,
            last_caps_at: None,
            tool_protocol: None,
            last_busy_slots: None,
            live_slots: vec![],
            model_size_bytes: None,
            placement_layers: None,
            chosen: None,
            fetched: None,
            condition_code: "stopped".into(),
            condition_since: ts,
            idle_unload_release: None,
            loaded_before_unload: None,
            open_requests: VecDeque::new(),
            turns: VecDeque::new(),
            events: VecDeque::new(),
            recent_turn_summaries: VecDeque::new(),
            busy_panes: vec![],
            resume_port: None,
            serves_local: false,
            local_digest: None,
            displaced: None,
            quiet_since: None,
            effective: None,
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

    fn can_resume(&self) -> Result<(), ApiError> {
        if self.orphan.is_some() {
            return Err(ApiError::new(Code::Orphan, format!("Stop the orphan of {} before resuming", self.p.name)));
        }
        if self.p.pause.is_some() && self.running() {
            return Err(ApiError::new(Code::Busy, format!("Stop {} before it starts again", self.p.name)));
        }
        Ok(())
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
        (self.last_health_at, self.last_caps_at, self.tool_protocol, self.last_busy_slots) = (None, None, None, None);
        self.live_slots.clear();
        self.open_requests.clear();
        (self.model_size_bytes, self.placement_layers) = (None, None);
        (self.idle_unload_release, self.loaded_before_unload) = (None, None);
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
    /// Refused while a role switch holds the instance at `at`, or the name its new one is to have. Only the switch
    /// itself acts on them meanwhile.
    fn not_held(&self, at: Option<usize>, name: &str) -> Result<(), ApiError> {
        let Some(sw) = &self.switching else { return Ok(()) };
        let id = at.map(|at| self.instances[at].p.instance_id.as_str());
        let named = at.map_or(name, |at| self.instances[at].p.name.as_str());
        let held = id.is_some_and(|id| sw.old.as_deref() == Some(id) || sw.new_instance.as_deref() == Some(id)) || named == sw.new_name;
        if held {
            let m = format!("a switch of {} holds it until it ends", json!(sw.role).as_str().unwrap_or("a role"));
            return Err(ApiError::new(Code::Busy, m).retryable().with("operation_id", sw.op.clone()));
        }
        Ok(())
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
    Telemetry,
    Turn,
    Event,
    Machine,
}

/// Nothing to tell of. That a server or measurement was read again with the same values and state is no news.
fn same(a: &Value, b: &Value) -> bool {
    match (a, b) {
        (Value::Object(a), Value::Object(b)) => {
            a.len() == b.len() && a.iter().all(|(k, v)| matches!(k.as_str(), "checked_at" | "at") || b.get(k).is_some_and(|bv| same(v, bv)))
        }
        (Value::Array(a), Value::Array(b)) => a.len() == b.len() && a.iter().zip(b).all(|(x, y)| same(x, y)),
        _ => a == b,
    }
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

/// What the profile asks the harness to send with each request: Runner has no default of its own for these. Said
/// only when the profile asks something, and only as asked: nobody here knows whether the harness sends it.
fn asked_of_harness(answer: &mut Value, profile: Option<&Profile>) {
    if let Some(d) = profile.map(Profile::request_defaults).filter(|d| !d.is_null()) {
        answer["request_defaults"] = d;
    }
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
            local_seen: Default::default(),
            adopting: Mutex::new(()),
            earlier_seen: Mutex::new(None),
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
        crate::fit::clean(&me.paths);
        me.take_over();
        let (a, b, c) = (me.clone(), me.clone(), me.clone());
        std::thread::spawn(move || a.housekeeping());
        std::thread::spawn(move || b.watch_endpoints());
        std::thread::spawn(move || c.poll_host());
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
                    serves_local: i.serves_local,
                    local_digest: i.local_digest.clone(),
                    local_override: i.p.local_override.clone(),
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
        let Ok(bytes) = setup::read_own(&path) else { return };
        let records = match serde_json::from_slice::<Records>(&bytes) {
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
            (i.serves_local, i.local_digest, i.p.local_override) = (r.serves_local, r.local_digest, r.local_override);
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
            st.endpoint_telemetry.insert(
                endpoint_id.clone(),
                EndpointTelemetry { condition_code: "not_answering".into(), condition_since: now(), ..EndpointTelemetry::default() },
            );
            st.endpoints.push(blank_endpoint(endpoint_id, name, url));
        }
        self.sync_conditions(&mut st);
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
            result: None,
        };
        st.operations.push_back(Op {
            p: p.clone(),
            now: now_,
            cancel: false,
            settled: false,
            asked: None,
            lost: None,
            bound_profile: None,
            pinned: None,
            retirement: None,
            waiters: 0,
            for_starts: false,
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
            let owned = st.switching.as_ref().is_some_and(|sw| sw.children.iter().any(|c| c == id));
            if owned {
                return Err(ApiError::new(Code::Busy, "a role switch owns this operation: cancel the switch while it waits"));
            }
            if st.switching.as_ref().is_some_and(|sw| sw.op == id && sw.past_stop) {
                let m = "the switch is past the old server's stop: it ends with the new one serving, or the old one back";
                return Err(ApiError::new(Code::Busy, m));
            }
            let Some(o) = st.op(id) else { return Err(ApiError::new(Code::NotFound, format!("no operation {id}"))) };
            if o.p.kind == Kind::Stop && o.p.phase != Phase::Draining {
                return Err(ApiError::new(Code::Busy, "a stop can be taken back only while it waits for the running turns"));
            }
            if o.p.kind == Kind::Pause && !matches!(o.p.phase, Phase::Queued | Phase::Waiting | Phase::Draining) {
                return Err(ApiError::new(Code::Busy, "a pause can be taken back only before the server is stopped"));
            }
            o.cancel = true;
            o.p.waiting_for.clear();
            let (kind, target, lost, p, retire) =
                (o.p.kind, o.p.target.clone(), o.lost.take().is_some(), o.p.clone(), o.retirement.is_some());
            if retire && let Some(i) = st.instances.all.values_mut().find(|i| i.p.instance_id == target) {
                // A person took its retirement back: it is theirs now, and nothing retires it again.
                let from = i.p.started_by;
                i.belongs_to(StartedBy::Cli);
                let reason = "a person cancelled its retirement, after its roles and panes had left it. It is theirs now".into();
                i.p.owner_change = Some(OwnerChange { from, at: now(), reason });
                (i.displaced, i.quiet_since, i.p.displaced_since) = (None, None, None);
                self.save_or_say(&st);
            } else if kind == Kind::Pause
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
        st.not_held(st.instances.named(name), name)?;
        if let Some(at) = st.instances.named(name) {
            st = self.when_settled(st, at);
            st.open()?;
        }
        st.not_held(st.instances.named(name), name)?;
        self.start_locked(&mut st, name, StartSource::Profile(profile), port, by)
    }

    fn start_locked(
        self: &Arc<Self>,
        st: &mut St,
        name: &str,
        source: StartSource<'_>,
        port: Option<u16>,
        by: StartedBy,
    ) -> Result<Operation, ApiError> {
        let at = st.instances.named(name);
        let local = matches!(source, StartSource::Local(_));
        let (profile, bound) = match source {
            StartSource::Local(profile) => (profile, None),
            StartSource::Bound(p) => (Some(p.profile_id.clone()), Some(p)),
            StartSource::Profile(id) => {
                let profile = id
                    .or_else(|| at.and_then(|at| st.instances[at].p.profile.as_deref()))
                    .ok_or_else(|| ApiError::new(Code::InvalidRequest, format!("{name} is new and needs a profile")))?;
                (Some(profile.to_owned()), None)
            }
        };
        if !local && let Some(id) = &profile {
            Profile::load(&self.paths.profiles(), id)?;
        }
        if let Some(at) = at {
            if let Some(pz) = &st.instances[at].p.pause {
                return Err(paused_error(name, pz, "starting it"));
            }
            let i = &st.instances[at];
            // One that serves the override is not the profile, though it keeps the role's profile beside it.
            let same = i.serves_local == local
                && (local || i.p.profile == profile)
                && port.is_none_or(|p| i.fixed_port == Some(p) || i.p.port == Some(p));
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
        if local
            && let Some(other) =
                st.instances.iter().find(|i| i.serves_local && i.p.name != name && (i.running() || i.p.operation_id.is_some()))
        {
            return Err(ApiError::new(Code::Busy, format!("the local override is served as {} already", other.p.name)));
        }
        st.may_own(by)?;
        let at = at.unwrap_or_else(|| {
            let id = self.id(st, "i");
            st.instances.add(Inst::new(id, name, by))
        });
        let i = &mut st.instances[at];
        i.p.profile = profile;
        i.serves_local = local;
        if !local {
            // An explicit profile start clears both displacement and any earlier override.
            (i.displaced, i.quiet_since, i.p.displaced_since) = (None, None, None);
            (i.local_digest, i.p.local_override) = (None, None);
        }
        i.belongs_to(by);
        i.fixed_port = port.or(i.fixed_port);
        let bound = bound.map(|p| (i.p.instance_id.clone(), p.clone()));
        Ok(self.begin(st, at, Kind::Start, false, None, move |me, op| me.do_start_checked(at, op, bound).map(|_| None)))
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
        st.not_held(Some(at), "")?;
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
        st.not_held(Some(at), "")?;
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
        {
            let st = self.lock();
            st.open()?;
            let at = st.find(who)?;
            st.not_held(Some(at), "")?;
            st.instances[at].can_resume()?;
            if st.instances[at].serves_local {
                drop(st);
                return self.resume_local(who, by);
            }
        }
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
            st.instances[at].can_resume()?;
            if st.instances[at].p.started_by == StartedBy::Desktop && by == StartedBy::Desktop {
                st.may_own(StartedBy::Desktop)?;
            }
            let running: Vec<String> = st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect();
            (at, st.instances[at].p.instance_id.clone(), st.instances[at].p.name.clone(), profile, running)
        };

        let mut checked_placement: Option<(u64, u64)> = None;
        if !force {
            match crate::fit::check_profile(&self.paths, self.env(), &self.limits, &checked_profile, running, &|| self.is_over()) {
                Ok(fit_view) => {
                    checked_placement = fit_view["gpu_layers"].as_u64().zip(fit_view["layers"].as_u64());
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
        st.instances[at].can_resume()?;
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
            if r.is_ok() {
                if let Some(pl) = checked_placement {
                    st.instances[at].placement_layers = Some(pl);
                }
                if st.instances[at].p.pause.is_some() {
                    st.instances[at].p.pause = None;
                    me.save_or_say(&st);
                }
                me.sync_conditions(&mut st);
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
            if !i.busy_panes.is_empty() {
                i.quiet_since = None;
            }
        }
        self.changed.notify_all();
    }

    /// Record the names of panes that are currently busy on `who`, so a pause waits for them between requests.
    pub fn set_busy_panes(&self, who: &str, panes: Vec<String>) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        if !panes.is_empty() {
            st.instances[at].quiet_since = None;
        }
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
        let init_panes = Self::effective_busy_panes(&st, at);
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
            let panes = Self::effective_busy_panes(&st, at);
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
        self.sync_conditions(&mut st);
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
        st.not_held(Some(at), "")?;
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
            let fresh_idle = i.p.active_requests == Some(0) && i.fresh.is_some_and(|t| t >= began);
            let unanswered = silent >= self.limits.missed_polls || i.missed >= self.limits.missed_polls;
            // More than one of these can be true by the time this looks. What a person asked for comes
            // first: they were told that it is so. Then the last turn's end, and the limit at last.
            self.notice_desktop_loss(&mut st);
            let (now, asked, lost, retirement) = st.op(op).map_or((false, None, None, None), |o| (o.now, o.asked, o.lost, o.retirement));
            // A retirement is withdrawn when what kept the server comes back, and takes no silence for idle. Once a
            // quit, a loss of the app or a shutdown joined it, it is their stop, as any other.
            let retire = retirement.is_some() && !now && asked.is_none() && lost.is_none();
            let asked = if retire { retirement } else { asked };
            let late = [asked, lost].iter().flatten().all(|w| w.over(began));
            let withdrawn = match self.retirable(&st, at, Some(op)) {
                Err(why) if retire => Some(why),
                _ if retire && st.instances[at].quiet_since.is_none() => Some("a pane returned during the drain"),
                _ if retire && unanswered => Some("it does not answer its health check"),
                _ => None,
            };
            let idle = if retire { fresh_idle } else { fresh_idle || orphan_idle || silent >= self.limits.missed_polls };
            let e = if st.cancelled(op) {
                cancelled()
            } else if let Some(why) = withdrawn {
                ApiError::new(Code::Cancelled, format!("its retirement was withdrawn: {why}"))
            } else if idle || now || late && lost.is_some() {
                // For a retirement: a fresh answer with no request, and all else looked at in this same hold, which
                // lasts to the first signal.
                return Ok(st);
            } else if late {
                let waited = asked.map_or(0, |w| w.limit.as_secs());
                let m = format!("it still had work after {waited} s, and goes on serving");
                ApiError::new(Code::DrainTimeout, m).retryable()
            } else {
                st = self.wait(st, Duration::from_millis(50));
                continue;
            };
            if retire {
                st.instances[at].quiet_since = None;
            }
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
                let fail = Failure { code: e.code, message: e.message.clone(), exit_code: None, signal: None, log_tail: vec![] };
                i.p.failure = Some(fail.clone());
                self.set_state(i, State::Failed);
                self.record_instance_failure_event(&mut st, at, &fail);
                st.settle(op);
                self.sync_conditions(&mut st);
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
        let (instance_id, profile_id, fixed, resume_port, serves_local) = {
            let st = self.lock();
            let i = &st.instances[at];
            (i.p.instance_id.clone(), i.p.profile.clone().unwrap_or_default(), i.fixed_port, i.resume_port, i.serves_local)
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
        // One started from the local override reads it again, as it is now. Gone, set aside or broken, it is
        // refused with the reason, and its profile is not served in its place.
        let serves = if serves_local {
            match crate::local::read(&self.paths) {
                crate::local::Found::Active(o) if expected.is_none() => Serves::Local(o),
                crate::local::Found::Active(_) => return Err(ApiError::new(Code::Internal, "an override is not bound to a profile")),
                crate::local::Found::Invalid(why) => return Err(crate::local::invalid(&self.paths, &why)),
                crate::local::Found::Absent => {
                    let why = "it is not there, or it is set aside. Start Primary again to serve its profile";
                    return Err(crate::local::invalid(&self.paths, why));
                }
            }
        } else {
            let profile = Profile::load(&self.paths.profiles(), &profile_id)?;
            if let Some((exp_id, exp_prof)) = expected
                && &profile != exp_prof
            {
                return Err(stale_conflict(exp_id, exp_prof));
            }
            Serves::Profile(Box::new(profile))
        };
        // A profile from the Hub whose file is not here is fetched first, held to the revision and the files of its
        // accepted fit by the pull's own checks, and served from where Runner put it. Only a fetch that every part's
        // digest checked starts it. No other profile reaches the network.
        let mut fetched: Option<(Profile, Fetched)> = None;
        if let Serves::Profile(p) = &serves
            && !p.model_path().is_file()
            && let Some(pin) = p.fetch_spec()
        {
            let known = self.lock().fetches.iter().find(|f| f.pin == pin).cloned().filter(Fetched::as_it_was);
            let receipt = match known {
                Some(known) => known,
                None => {
                    let (target, revision, files) = pin.clone();
                    let result = self.fetch_for_start(op, &target, &revision, files)?;
                    let stamps = Fetched::stamps_of(&result).ok_or_else(Fetched::changed)?;
                    let receipt = Fetched { pin: pin.clone(), result, stamps };
                    if receipt.result["check"] == "sha256" {
                        let mut st = self.lock();
                        st.fetches.retain(|f| f.pin != pin);
                        st.fetches.push_back(receipt.clone());
                        while st.fetches.len() > 16 {
                            st.fetches.pop_front();
                        }
                    }
                    receipt
                }
            };
            let r = &receipt.result;
            let target = &pin.0;
            let path =
                r["path"].as_str().map(PathBuf::from).filter(|f| f.is_file()).ok_or_else(|| {
                    ApiError::new(Code::Internal, "the fetch named no model file that is there").with("fetched", r.clone())
                })?;
            if r["check"] != "sha256" {
                let why = format!(
                    "{target} is fetched to {}, but the Hub gives no digest for some of its parts, so they were held to their \
                     sizes only, and it is not started on that. To serve it as it is, set model.path to that file",
                    path.display()
                );
                return Err(ApiError::new(Code::ModelUnverified, why).with("path", path.display().to_string()).with("fetched", r.clone()));
            }
            fetched = Some((p.served_from(&path)?, receipt));
        }
        let served = match (&serves, &fetched) {
            (_, Some((p, _))) => Some(p),
            (Serves::Profile(p), None) => Some(&**p),
            (Serves::Local(_), None) => None,
        };
        let (model_path, min_runner) = match (&serves, served) {
            (_, Some(p)) => (p.model_path().to_path_buf(), p.min_runner.clone()),
            (Serves::Local(o), None) => (o.file.clone(), None),
            (Serves::Profile(_), None) => unreachable!("a profile is served"),
        };
        // What the override was when it was read, to hold against it again just before Runner starts: the probes
        // below take time, and the file may change meanwhile.
        let held = match &serves {
            Serves::Local(o) => Some((o.digest.clone(), o.model_stamp())),
            Serves::Profile(_) => None,
        };
        // Runner may print what it was given, and a private value would land in its log and a failure's tail.
        let private = matches!(&serves, Serves::Local(o) if o.has_private());
        if !model_path.is_file() {
            return Err(ApiError::new(Code::ModelNotFound, format!("no model file at {}", model_path.display())));
        }
        process::cpu_runs_runner()?;
        let env = self.env();
        let binary = self.start_binary(env)?;
        let checks = releases::checks_of(&self.paths, &binary);
        let version = setup::check_version(&binary, min_runner.as_deref(), env, self.limits.version_timeout)?;
        // An automatic context, and the fields Runner would do without in silence, are asked of this binary in this
        // environment, before a port is claimed.
        let chosen = match served {
            Some(p) => crate::fit::plan_start(&binary, &version, env, &self.limits, p, &|| self.lock().cancelled(op))?,
            None => None,
        };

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
            if fetched.is_none() && !exp_prof.model_path().is_file() {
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

        let is_restart = st.op(op).is_some_and(|o| o.p.kind == Kind::Restart);
        // What is kept of the arguments holds none of the override's private values, and of its variables only
        // their names.
        let (arguments, recorded, over) = match &serves {
            Serves::Profile(p) => {
                let p = fetched.as_ref().map_or(&**p, |(q, _)| q);
                let a = p.arguments_with(number, std::process::id(), chosen.as_ref().map(|c| (c.tokens, c.kv.as_deref())));
                let kept = a.iter().map(|a| a.to_string_lossy().into_owned()).collect();
                (a, kept, p.environment())
            }
            Serves::Local(o) => (o.arguments(number, std::process::id()), o.recorded(number, std::process::id()), o.env.clone()),
        };
        let model_size_bytes = std::fs::metadata(&model_path).ok().map(|m| m.len());
        let output = Output::new(&self.paths.logs().join(&st.instances[at].p.instance_id), self.limits.log_cap, self.limits.log_keep)
            .map_err(|e| ApiError::internal("the log", e))?;
        let i = &mut st.instances[at];
        i.forget_process();
        i.effective = None;
        i.turns.clear();
        i.events.clear();
        i.recent_turn_summaries.clear();
        i.model_size_bytes = model_size_bytes;
        i.chosen = chosen;
        i.fetched = fetched.as_ref().map(|(_, r)| r.result.clone());
        i.p.failure = None;
        i.p.port = Some(number);
        i.p.url_here = Some(format!("http://127.0.0.1:{number}"));
        i.p.binary = Some(binary.to_string_lossy().into_owned());
        i.p.binary_checks = checks;
        i.p.runner_version = Some(version);
        i.arguments = recorded;
        i.environment_names = env.keys().map(|k| k.to_string_lossy().into_owned()).chain(over.iter().map(|(n, _)| n.clone())).collect();
        i.environment_names.sort();
        i.environment_names.dedup();
        match serves {
            Serves::Profile(p) => i.profile = Some(*p),
            Serves::Local(o) => {
                i.profile = None;
                (i.p.local_override, i.local_digest) = (Some(o.shown()), Some(o.digest));
            }
        }
        (i.stop_asked, i.sigkilled, i.stuck, i.active, i.missed) = (false, false, false, State::Serving, 0);
        (i.refused, i.fresh, i.last_poll, i.load_generation, i.ended) = (None, None, None, None, None);
        // On disk before there is a process, so that a disk that takes nothing starts nothing.
        self.save(&st).map_err(|e| ApiError::internal("managed.json", e))?;

        if let Some((digest, stamp)) = &held {
            let same = matches!(crate::local::read(&self.paths),
                crate::local::Found::Active(now) if &now.digest == digest && now.model_stamp() == *stamp);
            if !same {
                return Err(crate::local::invalid(&self.paths, "it changed while Runner was being checked. Start Primary again"));
            }
        }
        if let Some((_, receipt)) = &fetched
            && !receipt.as_it_was()
        {
            return Err(Fetched::changed());
        }
        let mut command = Command::new(&binary);
        command.args(&arguments).env_clear().envs(env).envs(over.iter().map(|(n, v)| (n, v))).current_dir("/");
        let (child, written) =
            process::spawn_piped(command).map_err(|e| ApiError::new(Code::NoBinary, format!("cannot start {}: {e}", binary.display())))?;
        if private {
            let note = "Runner's output is not kept for this start: the local override holds values that stay private, and Runner may print them. Start Runner with it in a terminal to see what it says.";
            output.discard(written, note);
        } else {
            output.read(written);
        }
        let pid = child.id();
        let i = &mut st.instances[at];
        i.output = Some(output);
        i.child = Some(child);
        i.p.pid = Some(pid);
        i.p.started_at = Some(now());
        self.set_state(i, State::Starting);
        if is_restart {
            self.record_instance_restarted_event(&mut st, at);
        }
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

    fn keep(self: &Arc<Self>, at: usize, port: u16, pid: u32) {
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, port));
        loop {
            let (state, generation) = {
                let mut st = self.lock();
                #[cfg(test)]
                if self.blind.load(std::sync::atomic::Ordering::SeqCst) {
                    drop(self.wait(st, Duration::from_millis(20)));
                    continue;
                }
                let watching_machine = st.machine_watchers > 0;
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
                let fast_serving = watching_machine || i.p.active_requests.is_some_and(|n| n > 0) || !i.live_slots.is_empty();
                let (tick, every) = match i.p.state {
                    State::Starting => (50, Some(self.limits.health_poll_starting)),
                    State::Draining => {
                        let poll =
                            self.limits.health_poll_starting.min(self.limits.yield_quiet_interval / 2).max(Duration::from_millis(10));
                        (25, Some(poll))
                    }
                    s if s.answers() => {
                        let poll = if fast_serving {
                            self.limits.health_poll_serving.min(self.limits.health_poll_watching)
                        } else {
                            self.limits.health_poll_serving
                        };
                        (200, Some(poll))
                    }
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
            self.ask_provenance(at);
        }
    }

    /// The other half of what a load runs with, once for each load, on a thread of its own: the keeper never waits
    /// for it, nor does anything else. Its answer is kept only for the same instance, process, start and load, and
    /// only while that one serves; a late one for anything else is dropped.
    fn ask_provenance(self: &Arc<Self>, at: usize) {
        let (id, addr, bind) = {
            let mut st = self.lock();
            let i = &mut st.instances[at];
            let (Some(port), true) = (i.p.port, i.p.state.answers()) else { return };
            let Some(e) = i.effective.as_mut().filter(|e| !e.asked) else { return };
            e.asked = true;
            (i.p.instance_id.clone(), SocketAddr::from((Ipv4Addr::LOCALHOST, port)), (e.pid, e.started_at.clone(), e.generation))
        };
        let me = self.clone();
        std::thread::spawn(move || {
            let answer = probe::provenance(addr, me.limits.health_timeout);
            let mut st = me.lock();
            let Ok(at) = st.find(&id) else { return };
            let i = &mut st.instances[at];
            let still = i.p.state.answers() && i.p.pid == Some(bind.0) && i.p.started_at == bind.1;
            let Some(e) = i.effective.as_mut().filter(|e| still && (e.pid, e.started_at.clone(), e.generation) == bind) else { return };
            e.prov = match answer {
                Ok(p) if p.loaded && p.generation == e.generation => Prov::Done(p.facts),
                // Of another load, or of none: not this one's, and this one is not asked again.
                _ => Prov::Failed,
            };
            me.changed.notify_all();
        });
    }

    /// A question without an answer that is its own.
    fn silent(&self, at: usize) {
        let mut st = self.lock();
        let mut notify = false;
        {
            let i = &mut st.instances[at];
            if i.p.state.answers() || i.p.state == State::Draining {
                i.missed += 1;
                if i.missed >= self.limits.missed_polls {
                    notify = true;
                    if i.p.warnings.is_empty() {
                        i.p.warnings = vec!["not_answering".into()];
                        i.p.active_requests = None;
                    }
                }
            }
        }
        if notify {
            self.sync_conditions(&mut st);
            self.changed.notify_all();
        }
    }

    fn apply(&self, at: usize, asked: Instant, health: Result<Health, ProbeError>, more: Option<Capabilities>) {
        let Ok(h) = health else { return self.silent(at) };
        let mut st = self.lock();
        let proc_gpu = st.instances[at].p.pid.and_then(|pid| st.machine_tracker.process_gpu_bytes(pid));
        let i = &mut st.instances[at];
        if !i.p.state.answers() && !matches!(i.p.state, State::Starting | State::Draining) {
            return;
        }
        if i.p.state == State::Starting && (more.is_none() || !h.ok) {
            return;
        }
        let poll_ts = now();
        let was_loaded = i.p.state != State::Starting && i.active == State::Serving;
        i.missed = 0;
        i.p.warnings.clear();
        i.p.active_requests = h.active_requests;
        i.last_rss_bytes = h.rss_bytes.or(i.last_rss_bytes);
        i.last_footprint_bytes = h.phys_footprint_bytes.or(i.last_footprint_bytes);
        i.last_health_at = Some(poll_ts.clone());
        i.fresh = Some(asked);
        if let Some(c) = more {
            // A new process or a new load begins its own; the same one keeps what it had.
            if let Some(pid) = i.p.pid {
                let same =
                    i.effective.as_ref().filter(|e| e.pid == pid && e.started_at == i.p.started_at && e.generation == h.load_generation);
                let (prov, done) = same.map_or((Prov::Pending, false), |e| (e.prov.clone(), e.asked));
                let caps = c.running.clone();
                i.effective =
                    Some(Effective { pid, started_at: i.p.started_at.clone(), generation: h.load_generation, caps, prov, asked: done });
            }
            i.load_generation = h.load_generation;
            i.p.runner_version = c.version.or(i.p.runner_version.take());
            i.p.slots = c.slots;
            i.p.context = c.context.or(i.p.context);
            i.p.resident_model = c.resident;
            i.tool_protocol = c.tool_protocol;
            i.last_caps_at = Some(poll_ts.clone());
        }
        let raw_busy = h.active_requests.unwrap_or(h.requests.len() as u64).max(h.requests.len() as u64);
        i.last_busy_slots = Some(i.p.slots.map_or(raw_busy, |tot| raw_busy.min(tot)));
        i.live_slots = h.requests;
        match &h.resident {
            Resident::Loaded(m) => i.p.resident_model = Some(m.clone()),
            Resident::Unloaded => {
                i.p.resident_model = None;
                i.tool_protocol = None;
                // Nothing is loaded: what the last load ran with is not what runs.
                i.effective = None;
            }
            Resident::NotSaid => {}
        }
        i.active = match h.resident {
            Resident::Unloaded if h.loading => State::Loading,
            Resident::Unloaded => State::Unloaded,
            _ => State::Serving,
        };
        if i.active == State::Serving {
            i.idle_unload_release = None;
            i.loaded_before_unload = Some((poll_ts.clone(), proc_gpu, i.last_footprint_bytes));
        } else if was_loaded && i.active == State::Unloaded {
            let (measured_at, prev_gpu, prev_fp) = i.loaded_before_unload.take().unwrap_or((poll_ts.clone(), None, None));
            let release = if let Some(g) = prev_gpu.filter(|b| *b > 0) {
                Release {
                    result: ReleaseResult::Confirmed,
                    measured_at,
                    gpu_used_before_bytes: None,
                    gpu_used_after_bytes: None,
                    process_gpu_bytes: Some(g),
                    process_rss_bytes: i.last_rss_bytes,
                    process_footprint_bytes: prev_fp,
                    ram_available_before_bytes: None,
                    ram_available_after_bytes: None,
                    released_bytes: Some(g),
                    message: format!("Unloaded. {} released. The next message loads the model again.", crate::telemetry::format_gb_1024(g)),
                }
            } else if let Some(fp) = prev_fp.filter(|b| *b > 0) {
                let after_fp = h.phys_footprint_bytes.unwrap_or(0);
                let dropped = fp.saturating_sub(after_fp);
                Release {
                    result: if dropped > 0 { ReleaseResult::Confirmed } else { ReleaseResult::NotConfirmed },
                    measured_at,
                    gpu_used_before_bytes: None,
                    gpu_used_after_bytes: None,
                    process_gpu_bytes: None,
                    process_rss_bytes: i.last_rss_bytes,
                    process_footprint_bytes: Some(fp),
                    ram_available_before_bytes: None,
                    ram_available_after_bytes: None,
                    released_bytes: (dropped > 0).then_some(dropped),
                    message: if dropped > 0 {
                        format!("Unloaded. {} released. The next message loads the model again.", crate::telemetry::format_gb_1024(dropped))
                    } else {
                        "Unloaded. The next message loads the model again.".into()
                    },
                }
            } else {
                Release {
                    result: ReleaseResult::NotConfirmed,
                    measured_at,
                    gpu_used_before_bytes: None,
                    gpu_used_after_bytes: None,
                    process_gpu_bytes: None,
                    process_rss_bytes: i.last_rss_bytes,
                    process_footprint_bytes: prev_fp,
                    ram_available_before_bytes: None,
                    ram_available_after_bytes: None,
                    released_bytes: None,
                    message: "Unloaded. The GPU memory could not be measured.".into(),
                }
            };
            i.idle_unload_release =
                Some(crate::telemetry::MemoryReleaseView { cause: crate::telemetry::ReleaseCause::IdleUnload, release });
        }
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
        self.sync_conditions(&mut st);
        self.changed.notify_all();
    }

    fn finish(&self, at: usize, ended: Ended) {
        let mut st = self.lock();
        let i = &mut st.instances[at];
        i.ended = Some(ended);
        i.collecting = false;
        let tail = i.output.as_ref().map(|o| o.tail()).unwrap_or_default();
        let mut failed_info: Option<Failure> = None;
        let next = if i.stop_asked {
            i.p.failure = None;
            State::Stopped
        } else {
            let (code, message) = why_ended(ended, i.p.state == State::Starting, i.refused.take(), &tail);
            let fail = Failure { code, message, exit_code: ended.code, signal: ended.signal, log_tail: tail };
            failed_info = Some(fail.clone());
            i.p.failure = Some(fail);
            State::Failed
        };
        i.forget_process();
        self.set_state(i, next);
        if let Some(fail) = &failed_info {
            self.record_instance_failure_event(&mut st, at, fail);
        }
        st.instances[at].effective = None;
        self.sync_conditions(&mut st);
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
        let mut st = self.lock();
        st.idle_since = None;
        st.clients += 1;
    }

    pub(crate) fn request_started(self: &Arc<Self>) -> PendingRequest {
        let mut st = self.lock();
        st.idle_since = None;
        st.detached += 1;
        PendingRequest(self.clone())
    }

    /// A connection ended. `desktop` says that the app was on it without saying `desktop.quit`: that is a crash, or a
    /// window that comes back in a moment.
    pub fn client_left(&self, desktop: bool) {
        self.client_left_conn(desktop, 0);
    }

    pub fn client_left_conn(&self, desktop: bool, conn_id: u64) {
        let mut st = self.lock();
        st.idle_since = None;
        st.clients -= 1;
        if let Some(d) = st.desktop.as_mut().filter(|_| desktop) {
            d.connections -= 1;
            if d.connections == 0 {
                d.gone = Some(Instant::now());
            }
        }
        if conn_id != 0 {
            let dropped_panes: Vec<String> = st.panes.iter().filter(|(_, p)| p.conn_id == conn_id).map(|(id, _)| id.clone()).collect();
            if !dropped_panes.is_empty() {
                for pid in dropped_panes {
                    st.panes.remove(&pid);
                    Self::drop_open_requests_for_pane(&mut st, &pid);
                }
                self.sync_conditions(&mut st);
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
        // A switch that the app asked for is taken back while nothing is stopped yet: nobody is there to see it
        // happen late. One past its stop ends as it would have, and what it starts is the app's like any other.
        if let Some(sw) = st.switching.as_ref().filter(|sw| sw.by == StartedBy::Desktop && !sw.past_stop) {
            let op = sw.op.clone();
            if let Some(o) = st.op(&op) {
                o.cancel = true;
            }
        }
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
            self.retire_displaced(&mut st);
            if st.clients > 0 || st.detached > 0 || st.at_work() || st.closing {
                st.idle_since = None;
            } else if st.idle_since.get_or_insert_with(Instant::now).elapsed() >= self.limits.supervisor_idle_exit {
                (st.closing, st.over) = (true, true);
                self.changed.notify_all();
                return;
            }
            drop(self.wait(st, Duration::from_millis(200)));
        }
    }

    fn poll_host(self: Arc<Self>) {
        loop {
            let host_poll = {
                let st = self.lock();
                if st.over {
                    return;
                }
                if st.machine_watchers > 0 {
                    Some((true, self.limits.machine_poll_watching))
                } else if st.telemetry_watchers > 0 {
                    Some((false, self.limits.telemetry_memory_poll))
                } else {
                    None
                }
            };
            if let Some((full_gpu, max_age)) = host_poll {
                self.refresh_host_if_needed(full_gpu, max_age);
            }
            let st = self.lock();
            if st.over {
                return;
            }
            let wait_for = match (st.machine_watchers > 0, st.telemetry_watchers > 0) {
                (true, _) => self.limits.machine_poll_watching.min(Duration::from_millis(200)),
                (false, true) => self.limits.telemetry_memory_poll.min(Duration::from_millis(200)),
                (false, false) => Duration::from_secs(1),
            };
            drop(self.wait(st, wait_for));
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
        // The override as it is now, read once, and only when an instance serves one.
        let local_now = st.instances.iter().any(|i| i.serves_local && i.child.is_some()).then(|| self.local_seen.get(&self.paths).0);
        let selected = self
            .env
            .get()
            .and_then(|env| setup::select_binary(&self.paths, env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str())).ok());
        st.instances
            .iter()
            .map(|i| {
                let mut p = i.p.clone();
                if let Some(at) = st.instances.all.iter().find(|(_, x)| x.p.instance_id == i.p.instance_id).map(|(at, _)| *at) {
                    p.busy_panes = Self::effective_busy_panes(st, at);
                    let target = PaneTarget::Instance(p.instance_id.clone());
                    p.bound_panes = st.panes.values().filter(|pane| pane.target == target).map(|pane| pane.pane_name.clone()).collect();
                    p.bound_panes.sort_unstable();
                }
                p.asked = Self::asked_of(i);
                p.effective = Self::effective_of(i);
                if let (Some(a), Some(e)) = (&p.asked, &p.effective) {
                    p.differences = Self::differences(a, e, st.machine_tracker.has_gpu());
                }
                p.artifact = Self::artifact_of(i);
                if i.orphan.as_ref().is_some_and(|o| !o.has_handle()) {
                    p.warnings.push("no_process_handle".into());
                }
                if i.child.is_some() && i.chosen.as_ref().is_some_and(|c| c.may_page) {
                    p.warnings.push("context_may_page".into());
                }
                if i.child.is_some() {
                    if let Some(now) = &selected
                        && p.binary.as_deref() != Some(&*now.to_string_lossy())
                    {
                        p.restart_needed.push("version".into());
                    }
                    if let (Some(id), Some(was)) = (&p.profile, &i.profile)
                        && Profile::load(&self.paths.profiles(), id)
                            .is_ok_and(|now| now.arguments(0, 0) != was.arguments(0, 0) || now.environment() != was.environment())
                    {
                        p.restart_needed.push("profile".into());
                    }
                    // The file changed since this one was started from it, or it is gone or set aside.
                    if i.serves_local
                        && !matches!(&local_now, Some(crate::local::Found::Active(o)) if Some(&o.digest) == i.local_digest.as_ref())
                    {
                        p.restart_needed.push("local_override".into());
                    }
                }
                p
            })
            .collect()
    }

    /// What an instance was started with, as far as it may be shown: the profile as it was launched, or the
    /// local override's recognized option values as its redaction shows them. Nothing before its first launch.
    fn asked_of(i: &Inst) -> Option<Value> {
        if i.serves_local {
            let words: Vec<&str> = i.p.local_override.as_ref()?["args"].as_array()?.iter().filter_map(Value::as_str).collect();
            let mut asked = json!({"source": "override", "context": null, "kv": null, "slots": 1, "gpu": null});
            let value = |w: &str| w.parse::<u64>().map_or_else(|_| json!(w), |n| json!(n));
            let mut k = 0;
            while k < words.len() {
                let (name, inline) = match words[k].split_once('=') {
                    Some((n, v)) if n.starts_with('-') => (n, Some(v)),
                    _ => (words[k], None),
                };
                let field = match name {
                    "-c" | "--context" => Some("context"),
                    "--kv" => Some("kv"),
                    "--parallel" => Some("slots"),
                    "--gpu" => Some("gpu"),
                    _ => None,
                };
                if let Some(field) = field {
                    let next = words.get(k + 1).filter(|n| !n.starts_with('-'));
                    if let Some(v) = inline.or_else(|| next.copied()) {
                        asked[field] = value(v);
                        k += usize::from(inline.is_none());
                    }
                }
                k += 1;
            }
            return Some(asked);
        }
        let q = i.profile.as_ref()?.fit_question();
        let mut asked = json!({"source": "profile", "context": q["context"], "kv": q["kv"], "slots": q["slots"], "gpu": q["gpu"]});
        // A context of `auto` is what the start chose, and so is the cache format it chose with it.
        if let Some(c) = i.chosen.as_ref().filter(|_| i.profile.as_ref().is_some_and(Profile::context_is_auto)) {
            (asked["context"], asked["context_mode"]) = (json!(c.tokens), json!("auto"));
            if let Some(kv) = &c.kv {
                asked["kv"] = json!(kv);
            }
        }
        Some(asked)
    }

    /// What the running process's load runs with: only for the process and the start it was asked of.
    fn current_load(i: &Inst) -> Option<&Effective> {
        i.effective.as_ref().filter(|e| i.child.is_some() && i.p.pid == Some(e.pid) && i.p.started_at == e.started_at)
    }

    fn effective_of(i: &Inst) -> Option<Value> {
        let e = Self::current_load(i)?;
        let (prov, word) = match &e.prov {
            Prov::Done(v) => (Some(v), "done"),
            Prov::Pending => (None, "pending"),
            Prov::Failed => (None, "failed"),
        };
        let from = |k: &str| prov.map_or(Value::Null, |v| v[k].clone());
        let (mut draft, mut batching) = (e.caps["draft"].clone(), e.caps["batching"].clone());
        // Runner's reasons are its own words, and may name what the override keeps private.
        let private = i.serves_local
            && i.p.local_override.as_ref().is_some_and(|o| {
                o["env_names"].as_array().is_some_and(|n| !n.is_empty())
                    || o["args"].as_array().is_some_and(|a| a.iter().any(|w| w.as_str().is_some_and(|w| w.contains(crate::local::PRIVATE))))
            });
        if private {
            for o in [&mut draft, &mut batching] {
                if o["reason"].is_string() {
                    o["reason"] = json!("(not kept: the override holds private values)");
                }
            }
        }
        Some(json!({
            "pid": e.pid, "started_at": e.started_at, "load_generation": e.generation,
            "context": e.caps["context"], "slots": e.caps["slots"], "kv": from("kv"),
            "device": from("device"), "gpu": from("gpu"), "gpu_layers": from("gpu_layers"),
            "layers": i.placement_layers.map(|(_, all)| all), "threads": from("threads"),
            "draft": draft, "batching": batching, "template": e.caps["template"], "tool_protocol": e.caps["tool_protocol"],
            "sampling": e.caps["sampling"], "lora": from("lora"), "provenance": word,
        }))
    }

    /// What is not as asked, of what both sides know. A private value is never compared.
    fn differences(asked: &Value, eff: &Value, has_gpu: Option<bool>) -> Vec<Value> {
        let mut out = vec![];
        let mut say = |field: &str, a: &Value, e: &Value, reason: String, severity: &str| {
            out.push(json!({"field": field, "asked": a, "effective": e, "reason": reason, "severity": severity}));
        };
        let known = |v: &Value| v.as_str() != Some(crate::local::PRIVATE);
        if let (Some(a), Some(e)) = (asked["context"].as_u64(), eff["context"].as_u64())
            && a != e
        {
            say("context", &asked["context"], &eff["context"], format!("The context is {e} tokens, not the {a} asked for."), "warning");
        }
        if let (Some(a), Some(e)) = (asked["slots"].as_u64(), eff["slots"].as_u64())
            && a != e
        {
            say("slots", &asked["slots"], &eff["slots"], format!("{e} slots run, not the {a} asked for."), "warning");
        }
        if let (Some(a), Some(e)) = (asked["kv"].as_str().filter(|k| *k != "auto" && known(&asked["kv"])), eff["kv"].as_str())
            && a != e
        {
            say("kv", &asked["kv"], &eff["kv"], format!("The KV cache is {e}, not the {a} asked for."), "warning");
        }
        let gpu = &asked["gpu"];
        let by_itself = gpu.is_null() || gpu == "auto";
        if by_itself
            && let (Some(g), Some(l)) = (eff["gpu_layers"].as_u64(), eff["layers"].as_u64())
            && g > 0
            && g < l
        {
            say("gpu_layers", &json!("auto"), &eff["gpu_layers"], format!("{g} of {l} layers on the GPU. Expect lower speed."), "warning");
        }
        if gpu != "off" && known(gpu) && eff["gpu"] == json!(false) && has_gpu == Some(true) {
            say("device", gpu, &eff["device"], "It runs on the CPU, and this computer has a GPU.".into(), "warning");
        }
        let d = &eff["draft"];
        if d["requested"] == json!(true) && d["active"] == json!(false) {
            let why = d["reason"].as_str().unwrap_or("Runner did not say why").to_string();
            say("draft", &json!(true), &json!(false), why, "warning");
        }
        let b = &eff["batching"];
        if eff["slots"].as_u64().is_some_and(|n| n > 1) && b["engaged"] == json!(false) {
            let why = b["reason"].as_str().unwrap_or("Runner did not say why").to_string();
            say("batching", &eff["slots"], &json!(false), why, "info");
        }
        out
    }

    /// The running process's model file: path and size as Dojo knew them at the launch, its digest as Runner knows
    /// it. Nothing is verified here.
    fn artifact_of(i: &Inst) -> Option<Value> {
        i.child.as_ref()?;
        let path = match (&i.fetched, i.serves_local) {
            (_, true) => i.p.local_override.as_ref()?["file"].clone(),
            (Some(f), false) => f["path"].clone(),
            (None, false) => json!(i.profile.as_ref()?.model_path()),
        };
        let prov = i.effective.as_ref().filter(|e| i.p.pid == Some(e.pid) && i.p.started_at == e.started_at).and_then(|e| match &e.prov {
            Prov::Done(v) => Some(v.clone()),
            _ => None,
        });
        let state = prov.as_ref().and_then(|v| v["sha256_state"].as_str().map(str::to_owned)).unwrap_or_else(|| "unknown".into());
        let digest = prov.as_ref().map_or(Value::Null, |v| v["sha256"].clone());
        // The trust word: Runner's verdict on the signature at load, once provenance has answered. Nothing here
        // checks a file itself.
        // A fetch whose every part matched the Hub's digest shows that the download is whole, not who made it.
        let fetched = i.fetched.as_ref().filter(|_| !i.serves_local);
        let hub = fetched.is_some_and(|f| f["check"] == "sha256");
        let check = match prov.as_ref().map(|v| v["signature"].as_str()) {
            Some(Some("verified")) => "signed",
            _ if hub => "hub_sha256",
            None => "unknown",
            Some(Some("unverified")) => "signature_unverified",
            Some(_) => "none",
        };
        let mut a = json!({"path": path, "size_bytes": i.model_size_bytes, "sha256": digest, "sha256_state": state, "check": check});
        if let Some(f) = fetched {
            let files: Vec<Value> = f["files"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|p| json!({"name": p["name"], "size_bytes": p["size_bytes"], "sha256": p["sha256"], "check": p["check"]}))
                .collect();
            a["fetched"] = json!({"model": f["model"], "revision": f["revision"], "check": f["check"], "files": files});
        }
        Some(a)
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
        let helper = roles.roles.helper.as_ref().filter(|_| role == Role::Helper);
        // While the role switches, nothing is started for it, and nobody is sent to the old server: the caller follows
        // the switch and asks again.
        let effective_now = if helper.is_some() { Role::Helper } else { Role::Primary };
        if let Some(sw) = st.switching.as_ref().filter(|sw| sw.role == effective_now) {
            return Ok(json!({"role":role,"effective_role":effective_now,"revision":roles.revision,"instance_id":null,
                "endpoint_id":null,"url":null,"target":null,"wait":sw.op}));
        }
        // While the local override is there, Primary serves it: in place of its profile or its attached server, and
        // also when Primary is not set. A configured Helper is not touched. A broken one is refused, never passed by.
        if helper.is_none() {
            match crate::local::read(&self.paths) {
                crate::local::Found::Active(o) => {
                    let (profile, revision) = (roles.roles.primary.as_ref().and_then(|t| t.profile_id.clone()), roles.revision);
                    return self.resolve_local(&mut st, role, revision, profile, o, by);
                }
                crate::local::Found::Invalid(why) => return Err(crate::local::invalid(&self.paths, &why)),
                crate::local::Found::Absent => {}
            }
        }
        let (effective, target) = match helper {
            Some(helper) => (Role::Helper, helper),
            None => (Role::Primary, roles.roles.primary.as_ref().ok_or_else(|| ApiError::new(Code::RoleNotSet, "Primary is not set"))?),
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
            answer["target"] = json!({"model":e.resident_model,"context":e.context,"slots":e.slots,
                "tool_protocol":st.endpoint_telemetry.get(id).and_then(|t| t.tool_protocol.as_deref())});
            return Ok(answer);
        }
        let profile = target.profile_id.clone().ok_or_else(|| ApiError::new(Code::RoleNotSet, "no profile for this role"))?;
        let existing = st
            .instances
            .iter()
            .filter(|i| i.p.profile.as_ref() == Some(&profile) && !i.serves_local)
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
                    "load_generation":i.load_generation,"started_at":i.p.started_at,"tool_protocol":i.tool_protocol});
                asked_of_harness(&mut answer, i.profile.as_ref());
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
        let op = self.start_locked(&mut st, &name, StartSource::Profile(Some(&profile)), None, by)?;
        answer["instance_id"] = json!(op.target);
        answer["wait"] = json!(op.operation_id);
        asked_of_harness(&mut answer, Profile::load(&self.paths.profiles(), &profile).ok().as_ref());
        Ok(answer)
    }

    /// Primary's instance while the local override is there: the one that serves it, started if there is none.
    /// A new one is named `local`, or another name when that one is taken, so that it never meets a profile's
    /// instance or an attached server.
    fn resolve_local(
        self: &Arc<Self>,
        st: &mut St,
        role: crate::roles::Role,
        revision: u64,
        profile: Option<String>,
        o: crate::local::Override,
        by: StartedBy,
    ) -> Result<Value, ApiError> {
        let mut answer = json!({"role":role,"effective_role":crate::roles::Role::Primary,"revision":revision,
            "instance_id":null,"endpoint_id":null,"url":null,"target":null,"wait":null,"override":o.shown()});
        let existing = st.instances.iter().filter(|i| i.serves_local).min_by_key(|i| (!i.p.state.answers(), i.p.state != State::Starting));
        let name = if let Some(i) = existing {
            if let Some(pause) = &i.p.pause {
                return Err(ApiError::new(Code::RolePaused, format!("{} is paused. Resume it before connecting", i.p.name))
                    .with("instance_id", i.p.instance_id.clone())
                    .with("since", pause.since.clone()));
            }
            if i.orphan.is_some() || i.stuck {
                return Err(ApiError::new(Code::Orphan, "resolve the previous process before using this role"));
            }
            if i.p.state.answers() && i.p.url_here.is_some() {
                // What it serves, which a change of the file since its start does not change: restart_needed says so.
                answer["override"] = json!(i.p.local_override);
                answer["url"] = json!(i.p.url_here);
                answer["instance_id"] = json!(i.p.instance_id);
                answer["target"] = json!({"model":i.p.resident_model,"context":i.p.context,"slots":i.p.slots,
                    "load_generation":i.load_generation,"started_at":i.p.started_at,"tool_protocol":i.tool_protocol});
                return Ok(answer);
            }
            i.p.name.clone()
        } else {
            let mut name = "local".to_string();
            let mut suffix = 2u64;
            while st.instances.named(&name).is_some() || st.endpoints.iter().any(|e| e.name == name) {
                name = alternate_name("local", suffix);
                suffix += 1;
            }
            name
        };
        let op = self.start_locked(st, &name, StartSource::Local(profile), None, by)?;
        answer["instance_id"] = json!(op.target);
        answer["wait"] = json!(op.operation_id);
        Ok(answer)
    }

    /// The resume of one that serves the local override: no profile to bind and no fit to check. The file is read
    /// again at the launch, and a broken or missing one fails the resume with the reason.
    fn resume_local(self: &Arc<Self>, who: &str, by: StartedBy) -> Result<Operation, ApiError> {
        let mut st = self.lock();
        st.open()?;
        let at = st.find(who)?;
        st = self.when_settled(st, at);
        st.open()?;
        let at = st.find(who)?;
        if let Some(op) = st.current_op(at) {
            if op.p.kind == Kind::Resume && !op.cancel && !op.settled {
                return Ok(op.p.clone());
            }
            if !op.settled {
                let id = op.p.operation_id.clone();
                return Err(ApiError::new(Code::Busy, "another operation runs on it").retryable().with("operation_id", id));
            }
        }
        let name = st.instances[at].p.name.clone();
        if st.instances[at].p.pause.is_none() {
            if st.instances[at].running() && st.instances[at].orphan.is_none() {
                let op = self.begin(&mut st, at, Kind::Resume, false, None, |_, _| Ok(None));
                st.settle(&op.operation_id);
                return Ok(op);
            }
            return Err(ApiError::new(Code::InvalidRequest, format!("{name} is not paused. Use start to start it")));
        }
        st.instances[at].can_resume()?;
        if st.instances[at].p.started_by == StartedBy::Desktop {
            if by == StartedBy::Desktop {
                st.may_own(StartedBy::Desktop)?;
                st.instances[at].belongs_to(StartedBy::Desktop);
            } else if st.desktop.is_none() {
                st.instances[at].belongs_to(StartedBy::Cli);
            }
        }
        st.instances[at].resume_port = st.instances[at].p.pause.as_ref().and_then(|pz| pz.port);
        Ok(self.begin(&mut st, at, Kind::Resume, false, None, move |me, op| {
            let r = me.do_start_checked(at, op, None);
            let mut st = me.lock();
            st.instances[at].resume_port = None;
            if r.is_ok() {
                if st.instances[at].p.pause.is_some() {
                    st.instances[at].p.pause = None;
                    me.save_or_say(&st);
                }
                me.sync_conditions(&mut st);
                me.changed.notify_all();
            }
            r.map(|_| None)
        }))
    }

    /// A start that says it is for Primary (`role`), or a plain one. For Primary the override is served while it is
    /// there, and a broken one is refused; without one Primary's profile. A profile beside it is refused: Primary has
    /// its own.
    pub fn start_as(
        self: &Arc<Self>,
        name: &str,
        profile: Option<&str>,
        port: Option<u16>,
        role: Option<crate::roles::Role>,
        by: StartedBy,
    ) -> Result<Operation, ApiError> {
        use crate::roles::Role;
        match role {
            None => return self.start(name, profile, port, by),
            Some(Role::Helper) => return Err(ApiError::new(Code::InvalidRequest, "role: a start says only that it is for primary")),
            Some(Role::Primary) if profile.is_some() => {
                return Err(ApiError::new(Code::InvalidRequest, "a start for primary takes no profile: Primary's own is used"));
            }
            Some(Role::Primary) => {}
        }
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
        st.not_held(st.instances.named(name), name)?;
        if st.switching.as_ref().is_some_and(|sw| sw.role == Role::Primary) {
            return Err(ApiError::new(Code::Busy, "Primary is being switched").retryable());
        }
        let primary = st.roles.get()?.roles.primary.clone();
        match crate::local::read(&self.paths) {
            crate::local::Found::Active(_) => {
                let profile = primary.and_then(|t| t.profile_id);
                self.start_locked(&mut st, name, StartSource::Local(profile), port, by)
            }
            crate::local::Found::Invalid(why) => Err(crate::local::invalid(&self.paths, &why)),
            crate::local::Found::Absent => match primary {
                Some(t) if t.endpoint_id.is_some() => {
                    Err(ApiError::new(Code::InvalidRequest, "Primary is an attached server, which Dojo does not start"))
                }
                Some(crate::roles::Target { profile_id: Some(p), .. }) => {
                    self.start_locked(&mut st, name, StartSource::Profile(Some(&p)), port, by)
                }
                _ => Err(ApiError::new(Code::RoleNotSet, "Primary is not set")),
            },
        }
    }

    // ------------------------------------------------------------------- switch

    /// Switch `role` to `profile_id` when both servers do not fit at once (`role.switch`): wait for the old server's
    /// panes and its turns, stop it, start the new one, and change the role only when that serves. When the new one
    /// cannot start, the old one is started again on its port and the role stays. `instance_id` and
    /// `profile_revision`, when given, are what the asker saw: a switch is not made of anything else.
    pub fn role_switch(self: &Arc<Self>, ask: SwitchAsk, by: StartedBy) -> Result<Operation, ApiError> {
        use crate::roles::Role;
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?.clone();
        if ask.base_revision.is_some_and(|r| r != roles.revision) {
            return Err(ApiError::new(Code::RoleConflict, "the roles changed. Refresh before switching"));
        }
        if let Some(sw) = &st.switching {
            return Err(ApiError::new(Code::Busy, "another role switch runs").retryable().with("operation_id", sw.op.clone()));
        }
        let new = Profile::load(&self.paths.profiles(), &ask.profile_id)?;
        if ask.profile_revision.is_some_and(|r| r != new.revision) {
            return Err(ApiError::new(Code::ProfileConflict, format!("profile {} changed since it was shown. Look again", ask.profile_id))
                .with("profile", ask.profile_id.as_str()));
        }
        let (target, other) = match ask.role {
            Role::Primary => (roles.roles.primary.clone(), roles.roles.helper.clone()),
            Role::Helper => (roles.roles.helper.clone(), roles.roles.primary.clone()),
        };
        if ask.role == Role::Primary && !matches!(crate::local::read(&self.paths), crate::local::Found::Absent) {
            return Err(ApiError::new(
                Code::InvalidRequest,
                "Primary serves the local override, not its profile. Turn the override off first",
            ));
        }
        let old_profile = target.as_ref().and_then(|t| t.profile_id.clone());
        if old_profile.as_deref() == Some(ask.profile_id.as_str()) {
            return Err(ApiError::new(Code::InvalidRequest, format!("{} is the role's profile already", ask.profile_id)));
        }
        let uses = |p: &str, i: &Inst| {
            i.p.profile.as_deref() == Some(p) && !i.serves_local && (i.running() || i.p.operation_id.is_some() || i.p.pause.is_some())
        };
        if let Some(i) = st.instances.iter().find(|i| uses(&ask.profile_id, i)) {
            return Err(ApiError::new(Code::Busy, format!("{} runs already as {}. Use role set", ask.profile_id, i.p.name)));
        }
        // The other role's server, or the new one, would be shared: it is not stopped, and it does not fit twice.
        let others = other.as_ref().and_then(|t| t.profile_id.clone());
        if others.is_some() && (others == old_profile || others.as_deref() == Some(ask.profile_id.as_str())) {
            return Err(ApiError::new(Code::Busy, "the other role uses that profile too. Change it first"));
        }
        let old = match &old_profile {
            None => None,
            Some(p) => {
                let all: Vec<usize> = st.instances.all.iter().filter(|(_, i)| uses(p, i)).map(|(at, _)| *at).collect();
                match all.as_slice() {
                    [] => None,
                    [at] => Some(*at),
                    _ => {
                        return Err(ApiError::new(
                            Code::Busy,
                            format!("more than one server runs {p}: which is the role's is not certain"),
                        ));
                    }
                }
            }
        };
        if let Some(asked) = &ask.instance_id {
            let now = old.map(|at| st.instances[at].p.instance_id.clone());
            if now.as_deref() != Some(asked.as_str()) {
                return Err(ApiError::new(Code::RoleConflict, "the role's server is another one now. Look again").with("instance_id", now));
            }
        }
        let old = match old {
            None => None,
            Some(at) => {
                self.may_stop_for_switch(&st, at)?;
                let i = &st.instances[at];
                let running = i.profile.clone().ok_or_else(|| ApiError::new(Code::Busy, format!("{} is not serving yet", i.p.name)))?;
                if ask.previous_started_at.as_ref().is_some_and(|t| i.p.started_at.as_ref() != Some(t)) {
                    return Err(ApiError::new(Code::RoleConflict, "the role's server was started again since it was shown. Look again")
                        .with("started_at", i.p.started_at.clone()));
                }
                Some(OldServer {
                    instance_id: i.p.instance_id.clone(),
                    profile: running,
                    port: i.p.port,
                    started_at: i.p.started_at.clone(),
                    pid: i.p.pid,
                    started_by: i.p.started_by,
                })
            }
        };
        let mut new_name = ask.profile_id.clone();
        let mut suffix = 2u64;
        while check_name(&new_name).is_err() || st.instances.named(&new_name).is_some() || st.endpoints.iter().any(|e| e.name == new_name) {
            new_name = alternate_name(&ask.profile_id, suffix);
            suffix += 1;
        }
        st.may_own(by)?;
        let p = self.enlist(&mut st, Kind::Switch, json!(ask.role).as_str().unwrap_or("primary").into(), false);
        st.switching = Some(Switching {
            profile_id: ask.profile_id.clone(),
            op: p.operation_id.clone(),
            role: ask.role,
            by,
            old: old.as_ref().map(|o| o.instance_id.clone()),
            new_name: new_name.clone(),
            new_instance: None,
            past_stop: false,
            port: None,
            children: vec![],
        });
        drop(st);
        self.changed.notify_all();
        let plan = SwitchPlan { role: ask.role, by, new, new_name, old, roles_revision: roles.revision };
        let (me, id) = (self.clone(), p.operation_id.clone());
        std::thread::spawn(move || {
            let result = me.switching(&id, &plan);
            let mut st = me.lock();
            // What it held goes, the old port with it, whatever the end.
            st.switching = None;
            let ended = result.map(|r| {
                if let Some(o) = st.op(&id) {
                    o.p.result = Some(r);
                }
                None
            });
            me.close(&mut st, &id, ended);
        });
        Ok(p)
    }

    /// Whether the switch may stop this server: one the app started and nobody took over, with one process that is
    /// known, not paused, and with nothing else to do.
    fn may_stop_for_switch(&self, st: &St, at: usize) -> Result<(), ApiError> {
        let i = &st.instances[at];
        if i.p.started_by != StartedBy::Desktop || i.p.owner_change.is_some() {
            let m = format!(
                "{} was started from a terminal, or a person kept it: the switch does not stop it. Stop it yourself, or use role set",
                i.p.name
            );
            return Err(ApiError::new(Code::InvalidRequest, m));
        }
        if i.orphan.is_some() || i.stuck {
            return Err(ApiError::new(Code::Orphan, format!("the process of {} is not known for certain", i.p.name)));
        }
        if i.p.pause.is_some() {
            return Err(ApiError::new(Code::Busy, format!("{} is paused. Resume or stop it first", i.p.name)));
        }
        if let Some(op) = st.operations.iter().find(|o| Some(&o.p.operation_id) == i.p.operation_id.as_ref() && !o.settled) {
            return Err(ApiError::new(Code::Busy, format!("another operation runs on {}", i.p.name))
                .with("operation_id", op.p.operation_id.clone()));
        }
        Ok(())
    }

    /// What must still hold before the old server is stopped, and up to the change of the role: the roles as they
    /// were, both profiles as they were, and the old one as it runs.
    fn switch_holds(&self, st: &St, plan: &SwitchPlan) -> Result<(), ApiError> {
        let roles = st.roles.get()?;
        if roles.revision != plan.roles_revision {
            return Err(ApiError::new(Code::RoleConflict, "the roles changed while the switch waited. Nothing was switched"));
        }
        if Profile::load(&self.paths.profiles(), &plan.new.profile_id).ok().as_ref() != Some(&plan.new) {
            return Err(ApiError::new(Code::ProfileConflict, format!("profile {} changed while the switch waited", plan.new.profile_id)));
        }
        if plan.role == crate::roles::Role::Primary && !matches!(crate::local::read(&self.paths), crate::local::Found::Absent) {
            return Err(ApiError::new(Code::InvalidRequest, "the local override appeared while the switch waited. Nothing was switched"));
        }
        if let Some(old) = &plan.old
            && Profile::load(&self.paths.profiles(), &old.profile.profile_id).ok().as_ref() != Some(&old.profile)
        {
            return Err(ApiError::new(
                Code::ProfileConflict,
                format!("profile {} changed, and is not what its server runs", old.profile.profile_id),
            ));
        }
        Ok(())
    }

    fn switch_phase(&self, st: &mut St, id: &str, phase: Phase, waiting_for: Vec<String>) {
        if let Some(o) = st.op(id)
            && (o.p.phase != phase || o.p.waiting_for != waiting_for)
        {
            (o.p.phase, o.p.waiting_for) = (phase, waiting_for);
            self.changed.notify_all();
        }
    }

    /// Wait for an operation of the switch's own to end.
    fn switch_await<'a>(&'a self, mut st: MutexGuard<'a, St>, op: &str) -> (MutexGuard<'a, St>, Option<Operation>) {
        loop {
            match st.op(op).map(|o| o.p.clone()) {
                Some(p) if p.phase.over() => return (st, Some(p)),
                None => return (st, None),
                Some(_) => st = self.wait(st, Duration::from_millis(50)),
            }
        }
    }

    fn switching(self: &Arc<Self>, id: &str, plan: &SwitchPlan) -> Result<Value, ApiError> {
        let mut result = json!({
            "role": plan.role,
            "from": plan.old.as_ref().map(|o| json!({"profile_id": o.profile.profile_id, "instance_id": o.instance_id, "port": o.port})),
            "to": {"profile_id": plan.new.profile_id, "profile_revision": plan.new.revision, "instance_id": null},
            "stop_operation": null, "start_operation": null, "restore_operation": null, "rollback": null,
        });
        // 1. The old server's panes and turns, then its stop, in the same hold as the last look.
        if let Some(old) = &plan.old {
            // The panes are waited for as long as they are busy; the turns as long as a stop waits for them.
            let mut draining: Option<Instant> = None;
            let mut st = self.lock();
            let stop = loop {
                if st.cancelled(id) || st.closing {
                    return Err(cancelled());
                }
                let at = st
                    .find(&old.instance_id)
                    .map_err(|_| ApiError::new(Code::RoleConflict, "the old server is gone. Nothing was switched"))?;
                self.switch_holds(&st, plan)?;
                self.may_stop_for_switch(&st, at)?;
                let i = &st.instances[at];
                if !i.running() || i.profile.as_ref() != Some(&old.profile) || i.p.started_at != old.started_at || i.p.pid != old.pid {
                    return Err(ApiError::new(Code::RoleConflict, "the old server is not what it was. Nothing was switched"));
                }
                let panes = Self::effective_busy_panes(&st, at);
                if !panes.is_empty() {
                    draining = None;
                    self.switch_phase(&mut st, id, Phase::Waiting, panes);
                    st = self.wait(st, Duration::from_millis(50));
                    continue;
                }
                let since = *draining.get_or_insert_with(Instant::now);
                let i = &st.instances[at];
                // An answer that came is no turn; one that did not come is not taken for idle.
                if i.missed >= self.limits.missed_polls {
                    return Err(ApiError::new(
                        Code::Unreachable,
                        format!("{} does not answer its health check. It is not taken for idle, and nothing was switched", i.p.name),
                    )
                    .retryable());
                }
                let idle = i.p.active_requests == Some(0) && i.fresh.is_some_and(|t| t >= since);
                if !idle {
                    if since.elapsed() >= self.limits.drain_timeout_default {
                        return Err(
                            ApiError::new(Code::DrainTimeout, format!("{} still had work. Nothing was switched", i.p.name)).retryable()
                        );
                    }
                    self.switch_phase(&mut st, id, Phase::Draining, vec!["active_requests".into()]);
                    st = self.wait(st, Duration::from_millis(50));
                    continue;
                }
                // Idle now, with nothing busy: the stop begins under this same hold, and its port is kept for a restore.
                let port = st.instances[at].port.take();
                let sw = st.switching.as_mut().expect("held");
                (sw.past_stop, sw.port) = (true, port);
                self.switch_phase(&mut st, id, Phase::Stopping, vec![]);
                match self.stop_at(&mut st, at, Kind::Stop, true, None, false) {
                    Ok(stop) => {
                        if let Some(sw) = st.switching.as_mut() {
                            sw.children.push(stop.operation_id.clone());
                        }
                        break stop;
                    }
                    Err(e) => {
                        // Nothing was stopped: the old one keeps its port, and the switch is as before its stop.
                        let sw = st.switching.as_mut().expect("held");
                        let port = sw.port.take();
                        sw.past_stop = false;
                        st.instances[at].port = port;
                        return Err(e);
                    }
                }
            };
            result["stop_operation"] = json!(stop.operation_id);
            let (back, ended) = self.switch_await(st, &stop.operation_id);
            st = back;
            match ended {
                Some(p) if p.phase == Phase::Done => {}
                other => {
                    // It may serve on. What was taken for it is given back.
                    if let (Ok(at), Some(port)) = (st.find(&old.instance_id), st.switching.as_mut().and_then(|sw| sw.port.take())) {
                        st.instances[at].port.get_or_insert(port);
                    }
                    let e = other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the old server's stop was lost"));
                    return Err(e.with("stop_operation", stop.operation_id));
                }
            }
        } else {
            // Nothing to stop: one taken back, or a supervisor that ends, starts nothing late.
            let mut st = self.lock();
            if st.cancelled(id) || st.closing {
                return Err(cancelled());
            }
            if let Some(sw) = st.switching.as_mut() {
                sw.past_stop = true;
            }
        }
        // 2. The new one, under the profile that was shown.
        let mut st = self.lock();
        self.switch_phase(&mut st, id, Phase::Loading, vec![]);
        let started = match self.switch_holds(&st, plan) {
            Ok(()) => self.start_locked(&mut st, &plan.new_name, StartSource::Bound(&plan.new), None, plan.by),
            Err(e) => Err(e),
        };
        let failed = match started {
            Err(e) => Some((e, None)),
            Ok(op) => {
                if let Some(sw) = st.switching.as_mut() {
                    sw.new_instance = Some(op.target.clone());
                    sw.children.push(op.operation_id.clone());
                }
                result["start_operation"] = json!(op.operation_id);
                result["to"]["instance_id"] = json!(op.target);
                let (back, ended) = self.switch_await(st, &op.operation_id);
                st = back;
                match ended {
                    Some(p) if p.phase == Phase::Done => None,
                    other => Some((
                        other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the new server's start was lost")),
                        Some(op.target),
                    )),
                }
            }
        };
        // 3. Only now the role, after one more look at all that must hold, and with what the new one runs.
        let committed = match &failed {
            Some(_) => None,
            None => {
                let new_id = result["to"]["instance_id"].as_str().unwrap_or_default().to_string();
                let runs = st
                    .find(&new_id)
                    .ok()
                    .is_some_and(|at| st.instances[at].profile.as_ref() == Some(&plan.new) && st.instances[at].p.state.answers());
                let set = crate::roles::Request::Set {
                    role: plan.role,
                    profile_id: Some(plan.new.profile_id.clone()),
                    endpoint_id: None,
                    base_revision: Some(plan.roles_revision),
                };
                let saved = match self.switch_holds(&st, plan) {
                    Err(e) => Err(e),
                    Ok(()) if !runs => Err(ApiError::new(Code::Exited, "the new server is not what was asked, or does not serve")),
                    Ok(()) => st.roles.get().and_then(|r| r.edit(&self.paths, &st.endpoints, set)),
                };
                match saved {
                    Ok(next) => {
                        st.roles = crate::roles::Stored(Ok(next));
                        self.changed.notify_all();
                        Some(())
                    }
                    Err(e) => {
                        // A role that was not saved leaves no new model serving in its place.
                        result["role_error"] = json!(e);
                        if let Ok(at) = st.find(&new_id) {
                            let stop = self.stop_at(&mut st, at, Kind::Stop, true, None, false)?;
                            if let Some(sw) = st.switching.as_mut() {
                                sw.children.push(stop.operation_id.clone());
                            }
                            let (back, ended) = self.switch_await(st, &stop.operation_id);
                            st = back;
                            if !ended.as_ref().is_some_and(|p| p.phase == Phase::Done) {
                                // The new one may serve on: the old one is not started beside it.
                                let why = ended
                                    .and_then(|p| p.error)
                                    .unwrap_or_else(|| ApiError::new(Code::Internal, "the new server's stop was lost"));
                                (result["rollback"], result["cleanup_error"]) = (json!("failed"), json!(why));
                                return Err(e.with("switch", result));
                            }
                        }
                        drop(st);
                        return self.switch_back(id, plan, e, result);
                    }
                }
            }
        };
        if committed.is_some() {
            return Ok(result);
        }
        let (e, _) = failed.expect("failed");
        drop(st);
        self.switch_back(id, plan, e, result)
    }

    /// The new one did not serve, or the role could not be saved: the old one is started again with its profile, on
    /// its port, and the switch ends failed with why, and with how the restore went.
    fn switch_back(self: &Arc<Self>, id: &str, plan: &SwitchPlan, why: ApiError, mut result: Value) -> Result<Value, ApiError> {
        let Some(old) = &plan.old else {
            result["rollback"] = json!("nothing_to_restore");
            return Err(why.with("switch", result));
        };
        let mut st = self.lock();
        self.switch_phase(&mut st, id, Phase::Loading, vec![]);
        let restored = (|| {
            let at = st.find(&old.instance_id)?;
            if Profile::load(&self.paths.profiles(), &old.profile.profile_id).ok().as_ref() != Some(&old.profile) {
                return Err(ApiError::new(
                    Code::ProfileConflict,
                    format!("profile {} changed, and is not restored as something else", old.profile.profile_id),
                ));
            }
            // Its port was kept: the restore has it, or says why not.
            if let Some(port) = st.switching.as_mut().and_then(|sw| sw.port.take()) {
                st.instances[at].port = Some(port);
            }
            let name = st.instances[at].p.name.clone();
            // It is started again as it was: its profile, its port, and its owner, whoever asked for the switch.
            let op = self.start_locked(&mut st, &name, StartSource::Bound(&old.profile), old.port, old.started_by)?;
            if let Some(sw) = st.switching.as_mut() {
                sw.children.push(op.operation_id.clone());
            }
            Ok(op)
        })();
        let restore = match restored {
            Err(e) => Err(e),
            Ok(op) => {
                result["restore_operation"] = json!(op.operation_id);
                let (back, ended) = self.switch_await(st, &op.operation_id);
                st = back;
                match ended {
                    Some(p) if p.phase == Phase::Done => Ok(()),
                    other => Err(other.and_then(|p| p.error).unwrap_or_else(|| ApiError::new(Code::Internal, "the restore was lost"))),
                }
            }
        };
        drop(st);
        match restore {
            Ok(()) => result["rollback"] = json!("restored"),
            Err(e) => {
                result["rollback"] = json!("failed");
                result["restore_error"] = json!(e);
            }
        }
        Err(why.with("switch", result))
    }

    /// `local` becomes `local.saved`, or the other way round, at the owner's request. A running instance is not
    /// touched: its `restart_needed` says that the file changed.
    pub fn local_toggle(&self, on: bool) -> Result<Value, ApiError> {
        self.lock().open()?;
        let v = crate::local::toggle(&self.paths, on)?;
        self.events.write("local_override", json!({"turned": if on { "on" } else { "off" }, "path": v["path"]}));
        self.changed.notify_all();
        Ok(v)
    }

    // ------------------------------------------------------------- displaced

    fn role_uses(st: &St, profile: Option<&str>) -> bool {
        st.roles.get().is_ok_and(|r| [&r.roles.primary, &r.roles.helper].into_iter().flatten().any(|t| t.profile_id.as_deref() == profile))
    }

    /// After a role change moved off `profile`: when no role uses it any more, its server is marked, if it is the one
    /// server of it and the app's. Nothing else is ever marked.
    fn mark_displaced(&self, st: &mut St, profile: &str) {
        if Self::role_uses(st, Some(profile)) {
            return;
        }
        let of: Vec<usize> = st
            .instances
            .all
            .iter()
            .filter(|(_, i)| i.p.profile.as_deref() == Some(profile) && !i.serves_local && i.running())
            .map(|(at, _)| *at)
            .collect();
        let why_not = match of.as_slice() {
            [] => return,
            [at] => {
                let i = &st.instances[*at];
                if !i.is_the_apps() || i.p.owner_change.is_some() {
                    Some("it is not the app's")
                } else if i.orphan.is_some() || i.stuck {
                    Some("its process is not known for certain")
                } else if i.p.pause.is_some() {
                    Some("it is paused")
                } else if st.not_held(Some(*at), "").is_err() {
                    Some("a role switch holds it")
                } else {
                    None
                }
            }
            _ => Some("more than one server runs the profile: which was the role's is not certain"),
        };
        if let Some(why) = why_not {
            self.events.write("instance_not_displaced", json!({"profile": profile, "reason": why}));
            return;
        }
        let i = &mut st.instances[of[0]];
        (i.displaced, i.quiet_since, i.p.displaced_since) = (Some(Instant::now()), None, Some(now()));
        self.events.write("instance_displaced", json!({"instance_id": i.p.instance_id, "profile": profile}));
    }

    /// Whether the marked server at `at` may stop now, but for how long that has been so: `own` is its own retirement
    /// stop, which is no other operation on it.
    fn retirable(&self, st: &St, at: usize, own: Option<&str>) -> Result<(), &'static str> {
        let i = &st.instances[at];
        if i.displaced.is_none() {
            return Err("it is not displaced");
        }
        if !i.is_the_apps() || i.p.owner_change.is_some() {
            return Err("it is not the app's any more");
        }
        if i.orphan.is_some() || i.stuck {
            return Err("its process is not known for certain");
        }
        if i.p.pause.is_some() {
            return Err("it is paused");
        }
        if i.serves_local {
            return Err("it serves the local override");
        }
        if st.not_held(Some(at), "").is_err() {
            return Err("a role switch holds it");
        }
        if Self::role_uses(st, i.p.profile.as_deref()) {
            return Err("a role uses its profile again");
        }
        let me = PaneTarget::Instance(i.p.instance_id.clone());
        if st.panes.values().any(|p| p.target == me) {
            return Err("a pane uses it");
        }
        if !i.open_requests.is_empty() || !Self::effective_busy_panes(st, at).is_empty() {
            return Err("a turn runs on it");
        }
        if !st.desktop.as_ref().is_some_and(|d| d.connections > 0 && d.gone.is_none()) {
            return Err("the app is not here, or may come back");
        }
        if st.closing {
            return Err("the supervisor ends");
        }
        if let Some(id) = &i.p.operation_id
            && Some(id.as_str()) != own
            && st.operations.iter().any(|o| &o.p.operation_id == id && !o.settled)
        {
            return Err("another operation runs on it");
        }
        Ok(())
    }

    /// The marked servers: a mark that no longer holds goes, and one whose server has been left alone for the
    /// reconnect interval (`desktop_grace`) begins its stop after the turns.
    fn retire_displaced(self: &Arc<Self>, st: &mut St) {
        let marked: Vec<usize> = st.instances.all.iter().filter(|(_, i)| i.displaced.is_some()).map(|(at, _)| *at).collect();
        for at in marked {
            let i = &st.instances[at];
            let over = !i.running()
                || !i.is_the_apps()
                || i.p.owner_change.is_some()
                || i.p.pause.is_some()
                || Self::role_uses(st, i.p.profile.as_deref());
            if over {
                let i = &mut st.instances[at];
                (i.displaced, i.quiet_since, i.p.displaced_since) = (None, None, None);
                self.changed.notify_all();
                continue;
            }
            let retiring =
                i.p.operation_id
                    .as_ref()
                    .is_some_and(|id| st.operations.iter().any(|o| &o.p.operation_id == id && o.retirement.is_some() && !o.p.phase.over()));
            if retiring {
                continue;
            }
            if self.retirable(st, at, None).is_err() {
                st.instances[at].quiet_since = None;
                continue;
            }
            let since = *st.instances[at].quiet_since.get_or_insert_with(Instant::now);
            if since.elapsed() < self.limits.desktop_grace {
                continue;
            }
            match self.stop_at(st, at, Kind::Stop, false, None, false) {
                Ok(op) => {
                    if let Some(o) = st.op(&op.operation_id) {
                        // A later explicit stop has its own deadline and is not withdrawn on a rebind.
                        o.retirement = o.asked.take();
                    }
                    let i = &st.instances[at];
                    self.events.write(
                        "instance_retiring",
                        json!({"instance_id": i.p.instance_id, "profile": i.p.profile, "operation_id": op.operation_id}),
                    );
                }
                Err(e) => self.events.write("instance_not_retired", json!({"instance_id": st.instances[at].p.instance_id, "error": e})),
            }
        }
    }

    pub fn role_request(&self, request: crate::roles::Request) -> Result<Value, ApiError> {
        let mut st = self.lock();
        st.open()?;
        // No role becomes a new user of either server while a switch runs, and the switching role is not set by hand.
        if let (Some(sw), crate::roles::Request::Set { .. } | crate::roles::Request::Clear { .. }) = (&st.switching, &request) {
            let m = "roles are not changed while a role switch runs. Ask again when it has ended";
            return Err(ApiError::new(Code::Busy, m).retryable().with("operation_id", sw.op.clone()));
        }
        let current = st.roles.get()?;
        let next = current.edit(&self.paths, &st.endpoints, request)?;
        if current.revision != next.revision {
            let before: Vec<String> =
                [&current.roles.primary, &current.roles.helper].into_iter().flatten().filter_map(|t| t.profile_id.clone()).collect();
            st.roles = crate::roles::Stored(Ok(next));
            // A server whose profile a role uses again is no longer displaced, now and not at the next look. Its
            // retirement, if one runs, is withdrawn by the supervisor: nobody took it over.
            let back: Vec<usize> = st
                .instances
                .all
                .iter()
                .filter(|(_, i)| i.displaced.is_some() && Self::role_uses(&st, i.p.profile.as_deref()))
                .map(|(at, _)| *at)
                .collect();
            for at in back {
                let i = &mut st.instances[at];
                (i.displaced, i.quiet_since, i.p.displaced_since) = (None, None, None);
                if let Some(id) = i.p.operation_id.clone()
                    && let Some(o) = st.op(&id).filter(|o| o.retirement.is_some() && !o.p.phase.over())
                {
                    o.retirement = None;
                    o.cancel |= !o.now && o.asked.is_none() && o.lost.is_none();
                }
            }
            for profile in before {
                self.mark_displaced(&mut st, &profile);
            }
            self.changed.notify_all();
        }
        // The same object as status and the watch give for the roles.
        Ok(self.roles_view(&st))
    }

    pub fn import_previous(&self) -> Result<Value, ApiError> {
        let previous = {
            let st = self.lock();
            st.open()?;
            if st.roles.get()?.revision != 0 {
                return Ok(json!({}));
            }
            crate::previous::Choice::read(&self.paths)?
        };
        let Some(previous) = previous else {
            return Ok(json!({}));
        };
        // Runner's inventory can take time. Recheck both the choice and the empty destination afterwards.
        let inventory = self.inventory_list(false)?;
        let Some(path) = previous.select(&inventory) else {
            return Ok(previous.describe(false));
        };
        let mut st = self.lock();
        st.open()?;
        if st.roles.get()?.revision != 0 {
            return Ok(json!({}));
        }
        st.roles = crate::roles::Stored(Ok(previous.save(&self.paths, &path)?));
        self.changed.notify_all();
        self.events.write("previous_model_imported", json!({"profile_id":"previous"}));
        Ok(previous.describe(true))
    }

    pub fn profile_request(&self, request: crate::profiles::Request) -> Result<Value, ApiError> {
        if matches!(request, crate::profiles::Request::Resolve { .. }) {
            self.lock().open()?;
            return crate::profiles::apply_with_cache(&self.paths.profiles(), request, |_| false, self.env());
        }
        let st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        crate::profiles::apply(&self.paths.profiles(), request, |id| {
            roles.uses_profile(id)
                || st.switching.as_ref().is_some_and(|s| s.profile_id == id)
                || st.instances.iter().any(|i| i.p.profile.as_deref() == Some(id))
        })
    }

    /// Which options the selected Runner and the model offer a saved profile or a draft of one, without holding the
    /// supervisor lock while Runner answers. A draft is read as a save reads it, and is not written.
    pub fn profile_options(&self, ask: crate::fit::OptionsAsk) -> Result<Value, ApiError> {
        self.profile_options_until(ask, &|| false)
    }

    pub(crate) fn profile_options_until(&self, ask: crate::fit::OptionsAsk, cancel: &dyn Fn() -> bool) -> Result<Value, ApiError> {
        self.lock().open()?;
        let (profile, revision) = match (ask.profile_id, ask.profile) {
            (Some(id), None) => {
                let p = Profile::load(&self.paths.profiles(), &id)?;
                let r = p.revision;
                (p, Some(r))
            }
            (None, Some(doc)) => {
                let id = doc
                    .get("profile_id")
                    .and_then(Value::as_str)
                    .filter(|s| crate::profile::plain_name(s))
                    .ok_or_else(|| ApiError::new(Code::ProfileInvalid, "profile_id: a draft names one").with("field", "profile_id"))?;
                (Profile::parse(id, &doc.to_string())?, None)
            }
            _ => return Err(ApiError::new(Code::InvalidRequest, "give profile_id of a saved profile, or profile, a draft of one")),
        };
        self.take_earlier(self.env());
        crate::fit::options(&self.paths, self.env(), &self.limits, &profile, revision, &|| cancel() || self.is_over())
    }

    /// List cached models via the selected Runner without holding the supervisor lock while waiting.
    pub fn inventory_list(&self, digests: bool) -> Result<Value, ApiError> {
        self.lock().open()?;
        self.take_earlier(self.env());
        crate::fit::inventory(&self.paths, self.env(), &self.limits, digests)
    }

    /// Check whether an existing local-file profile fits on this machine without holding the supervisor lock while waiting.
    pub fn fit_check(&self, profile_id: &str) -> Result<Value, ApiError> {
        self.fit_check_until(profile_id, &|| false)
    }

    pub(crate) fn fit_check_until(&self, profile_id: &str, cancel: &dyn Fn() -> bool) -> Result<Value, ApiError> {
        let running = {
            let st = self.lock();
            st.open()?;
            st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect()
        };
        let profile = Profile::load(&self.paths.profiles(), profile_id)?;
        self.take_earlier(self.env());
        crate::fit::check_profile(&self.paths, self.env(), &self.limits, &profile, running, &|| cancel() || self.is_over())
    }

    /// The models this computer can run without a download, for the Runner tab: `fit::choices`. A look: unlike
    /// `inventory.list`, it does not copy the earlier Runner in.
    pub fn model_choices(&self) -> Result<Value, ApiError> {
        self.lock().open()?;
        let mut choices = crate::fit::choices(&self.paths, self.env(), &self.limits);
        if choices["runner_version"].is_null()
            && let Some((version, notice)) = self.earlier_notice()
        {
            choices["earlier_runner"] = json!(version);
            choices["errors"] = json!([notice]);
        }
        Ok(choices)
    }

    /// What a start of a saved profile or a model file would choose now, for the Runner tab: `fit::preview`. Ends
    /// when `cancel` says so, as when the tab asks about another choice, or when the supervisor ends.
    pub fn fit_preview_until(&self, ask: &crate::fit::PreviewAsk, cancel: &dyn Fn() -> bool) -> Result<Value, ApiError> {
        let running = {
            let st = self.lock();
            st.open()?;
            st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect()
        };
        // A look, like `model.choices`: the earlier Runner is not copied in for it.
        let mut preview = crate::fit::preview(&self.paths, self.env(), &self.limits, ask, running, &|| cancel() || self.is_over())?;
        if preview["missing"][0]["code"] == "no_runner"
            && let Some((_, notice)) = self.earlier_notice()
        {
            preview["missing"][0]["message"] = json!(notice);
        }
        Ok(preview)
    }

    /// Check whether a model on the Hub fits on this computer, from its header, before it is fetched. Ends when
    /// `cancel` says so, as when its client goes away, or when the supervisor ends.
    pub fn fit_model(&self, ask: &crate::fit::Ask, cancel: &dyn Fn() -> bool) -> Result<Value, ApiError> {
        let running = {
            let st = self.lock();
            st.open()?;
            st.instances.iter().filter(|i| i.running()).map(|i| i.p.instance_id.clone()).collect()
        };
        let over = || cancel() || self.is_over();
        self.take_earlier(self.env());
        crate::fit::check_model(&self.paths, self.env(), &self.limits, &self.outside.hub, ask, running, &over)
    }

    // --------------------------------------------------------------- telemetry

    fn local_pids(st: &St) -> Vec<u32> {
        let mut pids: Vec<u32> = st.instances.iter().filter(|i| i.running()).filter_map(|i| i.p.pid).collect();
        for et in st.endpoint_telemetry.values() {
            if let Some(p) = et.pid.filter(|p| process::alive(*p)) {
                pids.push(p);
            }
        }
        pids.sort_unstable();
        pids.dedup();
        pids
    }

    fn refresh_host_if_needed(&self, full_gpu: bool, max_age: Duration) {
        struct ClearFlight<'a> {
            sup: &'a Supervisor,
            flight_gen: u64,
            armed: bool,
        }
        impl Drop for ClearFlight<'_> {
            fn drop(&mut self) {
                if self.armed {
                    let mut st = self.sup.lock();
                    if st.host_flight.in_flight.is_some_and(|(g, _)| g == self.flight_gen) {
                        st.host_flight.in_flight = None;
                        self.sup.changed.notify_all();
                    }
                }
            }
        }

        let (flight_gen, query) = {
            let mut st = self.lock();
            loop {
                if st.over {
                    return;
                }
                let now_inst = Instant::now();
                let needed = if full_gpu {
                    st.machine_tracker.needs_full_refresh(now_inst, max_age)
                } else {
                    st.machine_tracker.needs_any_refresh(now_inst, max_age)
                };
                if !needed {
                    return;
                }
                if let Some((active_gen, active_full)) = st.host_flight.in_flight {
                    while !st.over && st.host_flight.in_flight.is_some_and(|(g, _)| g == active_gen) {
                        st = self.wait(st, Duration::from_millis(200));
                    }
                    if st.over {
                        return;
                    }
                    let satisfied = if full_gpu {
                        active_full && st.host_flight.done_full_gen >= active_gen
                    } else {
                        st.host_flight.done_any_gen >= active_gen
                    };
                    if satisfied {
                        return;
                    }
                    continue;
                }
                st.host_flight.next_gen += 1;
                let flight_gen = st.host_flight.next_gen;
                st.host_flight.in_flight = Some((flight_gen, full_gpu));
                let q = crate::telemetry::HostQuery {
                    full_gpu,
                    poll_gpu: st.machine_tracker.should_poll_gpu(now_inst),
                    pids: Self::local_pids(&st),
                    driver_timeout: self.limits.driver_timeout,
                };
                break (flight_gen, q);
            }
        };

        let mut guard = ClearFlight { sup: self, flight_gen, armed: true };
        let sample = self.outside.host.read(&query);
        let mut st = self.lock();
        guard.armed = false;
        if st.host_flight.in_flight.is_some_and(|(g, _)| g == flight_gen) {
            st.host_flight.in_flight = None;
        }
        if flight_gen > st.host_flight.done_any_gen {
            st.machine_tracker.apply(sample, full_gpu, Instant::now(), self.limits.missed_polls, self.limits.driver_hang_backoff);
            st.host_flight.done_any_gen = flight_gen;
            if full_gpu {
                st.host_flight.done_full_gen = flight_gen;
            }
            self.sync_conditions(&mut st);
        }
        self.changed.notify_all();
    }

    fn eval_instance_condition(&self, st: &St, i: &Inst, open_requests_count: usize) -> (String, String) {
        let (ram_total, ram_avail) = st.machine_tracker.ram_numbers();
        let free_vram = st.machine_tracker.min_free_vram_for(i.p.pid);
        let turns: Vec<_> = i.recent_turn_summaries.iter().cloned().collect();
        crate::telemetry::evaluate_condition(&crate::telemetry::ConditionInput {
            managed_state: Some(i.p.state),
            paused: i.p.pause.is_some(),
            process_running: i.running(),
            reachable: i.p.state.answers(),
            missed_polls: i.missed,
            missed_limit: self.limits.missed_polls,
            ram_total_bytes: ram_total,
            ram_available_bytes: ram_avail,
            free_vram_bytes: free_vram,
            placement_layers: i.placement_layers,
            slots_total: i.p.slots,
            slots_busy: i.last_busy_slots,
            open_requests_count,
            live: &i.live_slots,
            active_requests: i.p.active_requests,
            load_generation: i.load_generation,
            recent_turns: &turns,
        })
    }

    fn eval_endpoint_condition(
        &self,
        st: &St,
        e: &Endpoint,
        et: Option<&EndpointTelemetry>,
        open_requests_count: usize,
    ) -> (String, String) {
        let (ram_total, ram_avail) = st.machine_tracker.ram_numbers();
        let local_pid = et.and_then(|t| t.pid).filter(|p| process::alive(*p));
        let free_vram = st.machine_tracker.min_free_vram_for(local_pid);
        let live: &[probe::LiveSlot] = et.map_or(&[], |t| &t.live_slots);
        let turns: Vec<_> = et.map_or_else(Vec::new, |t| t.recent_turn_summaries.iter().cloned().collect());
        crate::telemetry::evaluate_condition(&crate::telemetry::ConditionInput {
            managed_state: None,
            paused: false,
            process_running: e.reachable,
            reachable: e.reachable,
            missed_polls: et.map_or(0, |t| t.missed),
            missed_limit: self.limits.missed_polls,
            ram_total_bytes: ram_total,
            ram_available_bytes: ram_avail,
            free_vram_bytes: free_vram,
            placement_layers: None,
            slots_total: e.slots,
            slots_busy: et.and_then(|t| t.busy_slots),
            open_requests_count,
            live,
            active_requests: et.and_then(|t| t.active_requests),
            load_generation: et.and_then(|t| t.load_generation),
            recent_turns: &turns,
        })
    }

    fn sync_conditions(&self, st: &mut St) {
        let ts = now();
        let keys: Vec<usize> = st.instances.all.keys().copied().collect();
        for at in keys {
            let open_cnt = st.instances[at].open_requests.len();
            let (code, _) = self.eval_instance_condition(st, &st.instances[at], open_cnt);
            let i = &mut st.instances[at];
            if i.condition_code != code {
                i.condition_code = code;
                i.condition_since = ts.clone();
            }
        }
        let ep_ids: Vec<String> = st.endpoints.iter().map(|e| e.endpoint_id.clone()).collect();
        for id in ep_ids {
            let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == id).cloned() else { continue };
            let open_cnt = st.endpoint_telemetry.get(&id).map_or(0, |t| t.open_requests.len());
            let (code, _) = self.eval_endpoint_condition(st, &e, st.endpoint_telemetry.get(&id), open_cnt);
            let entry = st.endpoint_telemetry.entry(id).or_default();
            if entry.condition_code != code {
                entry.condition_code = code;
                entry.condition_since = ts.clone();
            }
        }
    }

    fn telemetry_view_for_instance(&self, st: &St, i: &Inst) -> crate::telemetry::TelemetryView {
        use crate::telemetry::{
            ConditionView, Measurement, MemoryBuildInput, MemoryReleaseView, OpenRequestView, ReleaseCause, SlotsView, TelemetryView,
            build_activity,
        };
        let open_requests: Vec<OpenRequestView> = i
            .open_requests
            .iter()
            .map(|r| OpenRequestView {
                request_id: r.request_id.clone(),
                pane_name: r.pane_name.clone(),
                role: r.role,
                sent_at: r.sent_at.clone(),
            })
            .collect();
        let (code, message) = self.eval_instance_condition(st, i, open_requests.len());
        let since = if code == i.condition_code && !i.condition_since.is_empty() {
            i.condition_since.clone()
        } else {
            i.last_health_at.clone().unwrap_or_else(|| i.p.state_since.clone())
        };
        let health_stale = i.running() && i.missed >= self.limits.missed_polls;

        let total_m = if !i.running() {
            Measurement::unavailable("slots", "runner_capabilities", "Runner is not running")
        } else if let Some(s) = i.p.slots {
            let at = i.last_caps_at.clone().or_else(|| i.last_health_at.clone()).unwrap_or_else(|| i.p.state_since.clone());
            Measurement::measured(s, "slots", at, "runner_capabilities").with_state(health_stale)
        } else {
            Measurement::unavailable("slots", "runner_capabilities", "Capabilities have not been read yet")
        };

        let busy_m = if !i.running() {
            Measurement::unavailable("slots", "runner_health", "Runner is not running")
        } else if let Some(b) = i.last_busy_slots {
            let at = i.last_health_at.clone().unwrap_or_else(|| i.p.state_since.clone());
            Measurement::measured(b, "slots", at, "runner_health").with_state(health_stale)
        } else {
            Measurement::unavailable("slots", "runner_health", "Health has not been read yet")
        };

        let live_current = i.running() && !health_stale;
        let (act_total, act_busy) = if live_current { (i.p.slots, i.last_busy_slots) } else { (None, None) };
        let live = if live_current { i.live_slots.clone() } else { Vec::new() };
        let activity = build_activity(act_total, act_busy, &live, &open_requests);

        let yield_rel =
            i.p.pause
                .as_ref()
                .and_then(|pz| pz.release.as_ref())
                .map(|r| MemoryReleaseView { cause: ReleaseCause::Yield, release: r.clone() });
        let release_ref = yield_rel.as_ref().or(i.idle_unload_release.as_ref());

        let local_pid = if i.running() { i.p.pid } else { None };
        let memory = st.machine_tracker.memory_view(
            &MemoryBuildInput {
                local_pid,
                no_pid_reason: "Runner is not running",
                cpu_only_profile: i.profile.as_ref().is_some_and(Profile::is_cpu_only),
                model_file_size_bytes: i.model_size_bytes,
                health_footprint_bytes: i.last_footprint_bytes,
                health_at: i.last_health_at.as_deref(),
                health_stale,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: release_ref,
            },
            self.limits.missed_polls,
        );

        let loaded = Self::current_load(i);
        TelemetryView {
            loaded_context: loaded.and_then(|e| e.caps["context"].as_u64()),
            loaded_gpu_layers: loaded.and_then(|e| match &e.prov {
                Prov::Done(provenance) => provenance["gpu_layers"].as_u64(),
                _ => None,
            }),
            instance_id: Some(i.p.instance_id.clone()),
            endpoint_id: None,
            name: i.p.name.clone(),
            at: i.last_health_at.clone(),
            tool_protocol: if i.running() { i.tool_protocol.clone() } else { None },
            condition: ConditionView { code, message, since },
            slots: SlotsView { total: total_m, busy: busy_m },
            live,
            open_requests,
            activity,
            memory,
        }
    }

    fn telemetry_view_for_endpoint(&self, st: &St, e: &Endpoint) -> crate::telemetry::TelemetryView {
        use crate::telemetry::{ConditionView, Measurement, MemoryBuildInput, OpenRequestView, SlotsView, TelemetryView, build_activity};
        let et = st.endpoint_telemetry.get(&e.endpoint_id);
        let open_requests: Vec<OpenRequestView> = et.map_or_else(Vec::new, |t| {
            t.open_requests
                .iter()
                .map(|r| OpenRequestView {
                    request_id: r.request_id.clone(),
                    pane_name: r.pane_name.clone(),
                    role: r.role,
                    sent_at: r.sent_at.clone(),
                })
                .collect()
        });
        let (code, message) = self.eval_endpoint_condition(st, e, et, open_requests.len());
        let fallback_since = e.checked_at.clone().unwrap_or_else(|| self.info.started_at.clone());
        let since = match et {
            Some(t) if t.condition_code == code && !t.condition_since.is_empty() => t.condition_since.clone(),
            _ => fallback_since,
        };
        let is_runner = e.server.as_deref() == Some("runner");
        let health_stale = et.is_some_and(|t| t.missed >= self.limits.missed_polls);

        let total_m = if !e.reachable && e.slots.is_none() {
            Measurement::unavailable("slots", "runner_capabilities", "Attached server does not answer")
        } else if !is_runner {
            Measurement::unavailable("slots", "runner_capabilities", "Attached server is not a Runner")
        } else if let Some(s) = e.slots {
            let at = et.and_then(|t| t.caps_at.clone()).or_else(|| e.checked_at.clone()).unwrap_or_else(|| self.info.started_at.clone());
            Measurement::measured(s, "slots", at, "runner_capabilities").with_state(!e.reachable || health_stale)
        } else {
            Measurement::unavailable("slots", "runner_capabilities", "Attached server did not report slots")
        };

        let busy_m = if !is_runner {
            Measurement::unavailable("slots", "runner_health", "Attached server is not a Runner")
        } else if let Some((b, h_at)) = et.and_then(|t| t.busy_slots.zip(t.health_at.clone())) {
            Measurement::measured(b, "slots", h_at, "runner_health").with_state(!e.reachable || health_stale)
        } else if !e.reachable {
            Measurement::unavailable("slots", "runner_health", "Attached server does not answer")
        } else {
            Measurement::unavailable("slots", "runner_health", "Attached server did not report health")
        };

        let (act_total, act_busy, live) = if is_runner && e.reachable && !health_stale {
            (e.slots, et.and_then(|t| t.busy_slots), et.map_or_else(Vec::new, |t| t.live_slots.clone()))
        } else {
            (None, None, Vec::new())
        };
        let activity = build_activity(act_total, act_busy, &live, &open_requests);

        let local_pid = if is_runner && e.reachable { et.and_then(|t| t.pid).filter(|p| process::alive(*p)) } else { None };
        let no_pid_reason = if !e.reachable {
            "Attached server does not answer"
        } else if !is_runner {
            "Attached server is not a Runner"
        } else {
            "Attached server is not a local process on this computer"
        };
        let memory = st.machine_tracker.memory_view(
            &MemoryBuildInput {
                local_pid,
                no_pid_reason,
                cpu_only_profile: false,
                model_file_size_bytes: None,
                health_footprint_bytes: et.and_then(|t| t.footprint_bytes),
                health_at: et.and_then(|t| t.health_at.as_deref()),
                health_stale: !e.reachable || health_stale,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            self.limits.missed_polls,
        );

        TelemetryView {
            loaded_context: None,
            loaded_gpu_layers: None,
            instance_id: None,
            endpoint_id: Some(e.endpoint_id.clone()),
            name: e.name.clone(),
            at: et.and_then(|t| t.health_at.clone()).or_else(|| e.checked_at.clone()),
            tool_protocol: if is_runner { et.and_then(|t| t.tool_protocol.clone()) } else { None },
            condition: ConditionView { code, message, since },
            slots: SlotsView { total: total_m, busy: busy_m },
            live,
            open_requests,
            activity,
            memory,
        }
    }

    /// Return `telemetry` (for one instance, one attached server, or all) and `machine`, refreshing the
    /// computer reading outside the supervisor lock when the last full sample is older than 2 seconds.
    pub fn telemetry_get(&self, instance_id: Option<&str>, endpoint_id: Option<&str>) -> Result<Value, ApiError> {
        if instance_id.is_some() && endpoint_id.is_some() {
            return Err(ApiError::new(Code::InvalidRequest, "choose instance_id or endpoint_id, not both"));
        }
        self.lock().open()?;
        self.refresh_host_if_needed(true, self.limits.machine_poll_watching);

        let st = self.lock();
        st.open()?;
        let active_pids = Self::local_pids(&st);
        let machine = st.machine_tracker.machine_view(&active_pids);
        let mut telemetry = Vec::new();
        match (instance_id, endpoint_id) {
            (None, None) => {
                for i in st.instances.iter() {
                    telemetry.push(self.telemetry_view_for_instance(&st, i));
                }
                for e in &st.endpoints {
                    telemetry.push(self.telemetry_view_for_endpoint(&st, e));
                }
            }
            (Some(who), None) => {
                if let Some(i) = st.instances.iter().find(|i| i.p.instance_id == who || i.p.name == who) {
                    telemetry.push(self.telemetry_view_for_instance(&st, i));
                } else if let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) {
                    telemetry.push(self.telemetry_view_for_endpoint(&st, e));
                } else {
                    return Err(ApiError::new(Code::NotFound, format!("no instance or attached server {who}")));
                }
            }
            (None, Some(who)) => {
                let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) else {
                    return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
                };
                telemetry.push(self.telemetry_view_for_endpoint(&st, e));
            }
            (Some(_), Some(_)) => unreachable!(),
        }
        Ok(json!(crate::telemetry::TelemetryResponse { telemetry, machine }))
    }

    fn effective_busy_panes(st: &St, at: usize) -> Vec<String> {
        let inst = &st.instances[at];
        let mut out = inst.busy_panes.clone();
        for p in st.panes.values() {
            if p.target == PaneTarget::Instance(inst.p.instance_id.clone()) {
                let has_open = inst.open_requests.iter().any(|r| r.pane_id == p.pane_id);
                if (p.busy || has_open) && !out.contains(&p.pane_name) {
                    out.push(p.pane_name.clone());
                }
            }
        }
        out
    }

    fn drop_open_requests_for_pane(st: &mut St, pane_id: &str) {
        for inst in st.instances.all.values_mut() {
            inst.open_requests.retain(|r| r.pane_id != pane_id);
        }
        for et in st.endpoint_telemetry.values_mut() {
            et.open_requests.retain(|r| r.pane_id != pane_id);
        }
    }

    fn push_bounded_event(
        seq: &mut u64,
        buf: &mut VecDeque<(u64, crate::telemetry::ReliabilityEventView)>,
        ev: crate::telemetry::ReliabilityEventView,
    ) {
        if buf.len() >= crate::limits::EVENTS_KEPT {
            buf.pop_front();
        }
        *seq += 1;
        buf.push_back((*seq, ev));
    }

    fn record_instance_failure_event(&self, st: &mut St, at: usize, fail: &Failure) {
        let event_id = self.id(st, "ev");
        let instance_id = st.instances[at].p.instance_id.clone();
        let mut details = serde_json::Map::new();
        details.insert("code".into(), json!(fail.code));
        if let Some(ec) = fail.exit_code {
            details.insert("exit_code".into(), Value::from(ec));
        }
        if let Some(sig) = fail.signal {
            details.insert("signal".into(), Value::from(sig));
        }
        let ev = crate::telemetry::ReliabilityEventView {
            event_id,
            instance_id: Some(instance_id),
            endpoint_id: None,
            at: now(),
            code: "runner_failed".into(),
            message: fail.message.clone(),
            severity: crate::telemetry::EventSeverity::Error,
            request_id: None,
            pane_name: None,
            role: None,
            details,
            held_by_harness: None,
        };
        let st_ref = &mut *st;
        Self::push_bounded_event(&mut st_ref.record_seq, &mut st_ref.instances[at].events, ev);
    }

    fn record_instance_restarted_event(&self, st: &mut St, at: usize) {
        let event_id = self.id(st, "ev");
        let instance_id = st.instances[at].p.instance_id.clone();
        let ev = crate::telemetry::ReliabilityEventView {
            event_id,
            instance_id: Some(instance_id),
            endpoint_id: None,
            at: now(),
            code: "restarted".into(),
            message: "Runner restarted".into(),
            severity: crate::telemetry::EventSeverity::Info,
            request_id: None,
            pane_name: None,
            role: None,
            details: serde_json::Map::new(),
            held_by_harness: None,
        };
        let st_ref = &mut *st;
        Self::push_bounded_event(&mut st_ref.record_seq, &mut st_ref.instances[at].events, ev);
    }

    /// Register or update a pane's Runner binding and busy flag (`d82.5.2.md` section 4), tied to `conn_id`.
    pub fn pane_use(&self, conn_id: u64, p: crate::telemetry::PaneUseParams) -> Result<(), ApiError> {
        if p.pane_id.trim().is_empty() || p.pane_name.trim().is_empty() {
            return Err(ApiError::new(Code::InvalidRequest, "pane_id and pane_name must not be empty"));
        }
        let mut st = self.lock();
        st.open()?;
        let target = match (p.instance_id.as_deref(), p.endpoint_id.as_deref()) {
            (Some(who), None) => {
                let Some(inst) = st.instances.iter().find(|i| i.p.instance_id == who || i.p.name == who) else {
                    return Err(ApiError::new(Code::NotFound, format!("no instance {who}")));
                };
                PaneTarget::Instance(inst.p.instance_id.clone())
            }
            (None, Some(who)) => {
                let Some(ep) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) else {
                    return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
                };
                PaneTarget::Endpoint(ep.endpoint_id.clone())
            }
            _ => return Err(ApiError::new(Code::InvalidRequest, "choose one instance_id or endpoint_id")),
        };
        if st.panes.get(&p.pane_id).is_some_and(|old| old.conn_id != conn_id) {
            return Err(ApiError::new(Code::Busy, "another connection has registered this pane"));
        }
        if st.panes.get(&p.pane_id).is_some_and(|old| old.target != target) {
            Self::drop_open_requests_for_pane(&mut st, &p.pane_id);
        }
        // A pane that comes, even for a moment between two looks, starts the interval of its server anew.
        if let PaneTarget::Instance(id) = &target
            && let Some(i) = st.instances.all.values_mut().find(|i| &i.p.instance_id == id)
        {
            i.quiet_since = None;
        }
        st.panes.insert(
            p.pane_id.clone(),
            PaneRecord { conn_id, pane_id: p.pane_id, pane_name: p.pane_name, _harness: p.harness, role: p.role, target, busy: p.busy },
        );
        self.sync_conditions(&mut st);
        self.changed.notify_all();
        Ok(())
    }

    /// Release a pane registration and drop any open requests belonging to it.
    pub fn pane_release(&self, conn_id: u64, pane_id: &str) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let owned = st.panes.get(pane_id).is_some_and(|p| conn_id == 0 || p.conn_id == conn_id);
        if owned {
            st.panes.remove(pane_id);
            Self::drop_open_requests_for_pane(&mut st, pane_id);
            self.sync_conditions(&mut st);
            self.changed.notify_all();
        }
        Ok(())
    }

    /// Record the start or completion of one turn from a registered pane (`d82.5.6.md` sections 3.3 and 4).
    pub fn turn_report(&self, report: crate::telemetry::TurnReportParams) -> Result<(), ApiError> {
        use crate::telemetry::{BuildTurnContext, OpenRequestRecord, build_turn_and_events, valid_request_id};
        if !valid_request_id(&report.request_id) {
            return Err(ApiError::new(
                Code::InvalidRequest,
                "request_id must have 1 to 64 characters from A-Z, a-z, 0-9, '.', '_', ':' and '-'",
            ));
        }
        let mut st = self.lock();
        st.open()?;
        let Some(pane) = st.panes.get(&report.pane_id).cloned() else {
            return Err(ApiError::new(Code::NotFound, format!("no registered pane {}", report.pane_id)));
        };

        match pane.target {
            PaneTarget::Instance(inst_id) => {
                let Some((&at, _)) = st.instances.all.iter().find(|(_, i)| i.p.instance_id == inst_id) else {
                    return Err(ApiError::new(Code::NotFound, format!("no instance {inst_id}")));
                };
                if report.is_start_only() {
                    let i = &mut st.instances[at];
                    if i.turns.iter().any(|(_, t)| t.request_id == report.request_id)
                        || i.open_requests.iter().any(|r| r.request_id == report.request_id)
                    {
                        return Ok(());
                    }
                    if i.open_requests.len() >= crate::limits::OPEN_REQUESTS_CAP {
                        i.open_requests.pop_front();
                    }
                    i.open_requests.push_back(OpenRequestRecord {
                        request_id: report.request_id,
                        pane_id: pane.pane_id,
                        pane_name: pane.pane_name,
                        role: pane.role,
                        run_id: report.run_id,
                        session_id: report.session_id,
                        sent_at: report.sent_at.unwrap_or_else(now),
                        start_load_generation: i.load_generation,
                    });
                    self.sync_conditions(&mut st);
                    self.changed.notify_all();
                    return Ok(());
                }

                let open_req = {
                    let i = &mut st.instances[at];
                    i.open_requests.iter().position(|r| r.request_id == report.request_id).and_then(|pos| i.open_requests.remove(pos))
                };
                if st.instances[at].turns.iter().any(|(_, t)| t.request_id == report.request_id) {
                    if report.harness.as_ref().and_then(|h| h.held_by_harness) == Some(true) {
                        for (_, ev) in &mut st.instances[at].events {
                            ev.mark_held(&report.request_id);
                        }
                    }
                    self.sync_conditions(&mut st);
                    self.changed.notify_all();
                    return Ok(());
                }

                let (slots_total, context_window, context_window_at, load_gen, prior_turns) = {
                    let i = &st.instances[at];
                    (
                        i.p.slots,
                        i.p.context,
                        i.last_caps_at.clone().or_else(|| i.last_health_at.clone()),
                        i.load_generation,
                        i.turns.iter().map(|(_, t)| t.clone()).collect::<Vec<_>>(),
                    )
                };
                let ctx = BuildTurnContext {
                    instance_id: Some(inst_id),
                    endpoint_id: None,
                    is_runner_target: true,
                    pane_name: pane.pane_name,
                    role: pane.role,
                    slots_total,
                    context_window,
                    context_window_at,
                    current_load_generation: load_gen,
                    open_request: open_req.as_ref(),
                    prior_turns: &prior_turns,
                };
                let (turn, summary, new_events) = build_turn_and_events(&ctx, &report, || self.id(&mut st, "ev"));
                {
                    let st_ref = &mut *st;
                    let i = &mut st_ref.instances[at];
                    if i.turns.len() >= crate::limits::TURNS_KEPT {
                        i.turns.pop_front();
                    }
                    st_ref.record_seq += 1;
                    i.turns.push_back((st_ref.record_seq, turn));
                    i.recent_turn_summaries.push_front(summary);
                    i.recent_turn_summaries.truncate(crate::limits::TURNS_KEPT);
                    for ev in new_events {
                        Self::push_bounded_event(&mut st_ref.record_seq, &mut i.events, ev);
                    }
                }
                self.sync_conditions(&mut st);
                self.changed.notify_all();
                Ok(())
            }
            PaneTarget::Endpoint(ep_id) => {
                let Some(ep) = st.endpoints.iter().find(|e| e.endpoint_id == ep_id).cloned() else {
                    return Err(ApiError::new(Code::NotFound, format!("no attached server {ep_id}")));
                };
                if report.is_start_only() {
                    let et = st.endpoint_telemetry.entry(ep_id).or_default();
                    if et.turns.iter().any(|(_, t)| t.request_id == report.request_id)
                        || et.open_requests.iter().any(|r| r.request_id == report.request_id)
                    {
                        return Ok(());
                    }
                    if et.open_requests.len() >= crate::limits::OPEN_REQUESTS_CAP {
                        et.open_requests.pop_front();
                    }
                    et.open_requests.push_back(OpenRequestRecord {
                        request_id: report.request_id,
                        pane_id: pane.pane_id,
                        pane_name: pane.pane_name,
                        role: pane.role,
                        run_id: report.run_id,
                        session_id: report.session_id,
                        sent_at: report.sent_at.unwrap_or_else(now),
                        start_load_generation: et.load_generation,
                    });
                    self.sync_conditions(&mut st);
                    self.changed.notify_all();
                    return Ok(());
                }

                let open_req = {
                    let et = st.endpoint_telemetry.entry(ep_id.clone()).or_default();
                    et.open_requests.iter().position(|r| r.request_id == report.request_id).and_then(|pos| et.open_requests.remove(pos))
                };
                if st.endpoint_telemetry.get(&ep_id).is_some_and(|et| et.turns.iter().any(|(_, t)| t.request_id == report.request_id)) {
                    if report.harness.as_ref().and_then(|h| h.held_by_harness) == Some(true)
                        && let Some(et) = st.endpoint_telemetry.get_mut(&ep_id)
                    {
                        for (_, ev) in &mut et.events {
                            ev.mark_held(&report.request_id);
                        }
                    }
                    self.sync_conditions(&mut st);
                    self.changed.notify_all();
                    return Ok(());
                }

                let (caps_at, load_generation, prior_turns) = {
                    let et = st.endpoint_telemetry.get(&ep_id);
                    (
                        et.and_then(|t| t.caps_at.clone()).or(ep.checked_at),
                        et.and_then(|t| t.load_generation),
                        et.map_or_else(Vec::new, |t| t.turns.iter().map(|(_, tv)| tv.clone()).collect()),
                    )
                };
                let ctx = BuildTurnContext {
                    instance_id: None,
                    endpoint_id: Some(ep_id.clone()),
                    is_runner_target: ep.server.as_deref() == Some("runner"),
                    pane_name: pane.pane_name,
                    role: pane.role,
                    slots_total: ep.slots,
                    context_window: ep.context,
                    context_window_at: caps_at,
                    current_load_generation: load_generation,
                    open_request: open_req.as_ref(),
                    prior_turns: &prior_turns,
                };
                let (turn, summary, new_events) = build_turn_and_events(&ctx, &report, || self.id(&mut st, "ev"));
                {
                    let st_ref = &mut *st;
                    let et = st_ref.endpoint_telemetry.entry(ep_id).or_default();
                    if et.turns.len() >= crate::limits::TURNS_KEPT {
                        et.turns.pop_front();
                    }
                    st_ref.record_seq += 1;
                    et.turns.push_back((st_ref.record_seq, turn));
                    et.recent_turn_summaries.push_front(summary);
                    et.recent_turn_summaries.truncate(crate::limits::TURNS_KEPT);
                    for ev in new_events {
                        Self::push_bounded_event(&mut st_ref.record_seq, &mut et.events, ev);
                    }
                }
                self.sync_conditions(&mut st);
                self.changed.notify_all();
                Ok(())
            }
        }
    }

    /// List finished turns newest-first (`d82.5.6.md` section 4).
    pub fn turn_list(&self, instance_id: Option<&str>, endpoint_id: Option<&str>, limit: Option<usize>) -> Result<Value, ApiError> {
        if instance_id.is_some() && endpoint_id.is_some() {
            return Err(ApiError::new(Code::InvalidRequest, "choose instance_id or endpoint_id, not both"));
        }
        let st = self.lock();
        st.open()?;
        let cap = limit.unwrap_or(crate::limits::LIST_LIMIT_DEFAULT);
        let turns: Vec<crate::telemetry::TurnView> = match (instance_id, endpoint_id) {
            (None, None) => {
                let mut all: Vec<(u64, crate::telemetry::TurnView)> = st
                    .instances
                    .iter()
                    .flat_map(|i| i.turns.iter().cloned())
                    .chain(st.endpoint_telemetry.values().flat_map(|et| et.turns.iter().cloned()))
                    .collect();
                all.sort_by_key(|a| std::cmp::Reverse(a.0));
                all.into_iter().take(cap).map(|(_, t)| t).collect()
            }
            (Some(who), None) => {
                if let Some(i) = st.instances.iter().find(|i| i.p.instance_id == who || i.p.name == who) {
                    i.turns.iter().rev().take(cap.min(crate::limits::TURNS_KEPT)).map(|(_, t)| t.clone()).collect()
                } else if let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) {
                    st.endpoint_telemetry.get(&e.endpoint_id).map_or_else(Vec::new, |et| {
                        et.turns.iter().rev().take(cap.min(crate::limits::TURNS_KEPT)).map(|(_, t)| t.clone()).collect()
                    })
                } else {
                    return Err(ApiError::new(Code::NotFound, format!("no instance or attached server {who}")));
                }
            }
            (None, Some(who)) => {
                let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) else {
                    return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
                };
                st.endpoint_telemetry.get(&e.endpoint_id).map_or_else(Vec::new, |et| {
                    et.turns.iter().rev().take(cap.min(crate::limits::TURNS_KEPT)).map(|(_, t)| t.clone()).collect()
                })
            }
            (Some(_), Some(_)) => unreachable!(),
        };
        Ok(json!(crate::telemetry::TurnListResponse { turns }))
    }

    /// List reliability events newest-first (`d82.5.6.md` section 4 and `d82.5.9.md` section 4).
    pub fn event_list(&self, instance_id: Option<&str>, endpoint_id: Option<&str>, limit: Option<usize>) -> Result<Value, ApiError> {
        if instance_id.is_some() && endpoint_id.is_some() {
            return Err(ApiError::new(Code::InvalidRequest, "choose instance_id or endpoint_id, not both"));
        }
        let st = self.lock();
        st.open()?;
        let cap = limit.unwrap_or(crate::limits::LIST_LIMIT_DEFAULT);
        let events: Vec<crate::telemetry::ReliabilityEventView> = match (instance_id, endpoint_id) {
            (None, None) => {
                let mut all: Vec<(u64, crate::telemetry::ReliabilityEventView)> = st
                    .instances
                    .iter()
                    .flat_map(|i| i.events.iter().cloned())
                    .chain(st.endpoint_telemetry.values().flat_map(|et| et.events.iter().cloned()))
                    .collect();
                all.sort_by_key(|a| std::cmp::Reverse(a.0));
                all.into_iter().take(cap).map(|(_, e)| e).collect()
            }
            (Some(who), None) => {
                if let Some(i) = st.instances.iter().find(|i| i.p.instance_id == who || i.p.name == who) {
                    i.events.iter().rev().take(cap.min(crate::limits::EVENTS_KEPT)).map(|(_, e)| e.clone()).collect()
                } else if let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) {
                    st.endpoint_telemetry.get(&e.endpoint_id).map_or_else(Vec::new, |et| {
                        et.events.iter().rev().take(cap.min(crate::limits::EVENTS_KEPT)).map(|(_, ev)| ev.clone()).collect()
                    })
                } else {
                    return Err(ApiError::new(Code::NotFound, format!("no instance or attached server {who}")));
                }
            }
            (None, Some(who)) => {
                let Some(e) = st.endpoints.iter().find(|e| e.endpoint_id == who || e.name == who) else {
                    return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
                };
                st.endpoint_telemetry.get(&e.endpoint_id).map_or_else(Vec::new, |et| {
                    et.events.iter().rev().take(cap.min(crate::limits::EVENTS_KEPT)).map(|(_, ev)| ev.clone()).collect()
                })
            }
            (Some(_), Some(_)) => unreachable!(),
        };
        Ok(json!(crate::telemetry::EventListResponse { events }))
    }

    pub fn status(&self) -> Result<Value, ApiError> {
        let st = self.lock();
        st.open()?;
        Ok(self.status_of(&st))
    }

    /// The roles, and beside them the state of the local override, which decides what Primary serves: a shell sees
    /// a toggle or a change of the file on the role, also without profiles or with an attached Primary.
    fn roles_view(&self, st: &St) -> Value {
        let mut v = st.roles.status();
        v["local_override"] = json!({"state": self.local_seen.state(&self.paths)});
        v
    }

    fn status_of(&self, st: &St) -> Value {
        json!({
            "supervisor": self.info,
            "roles":self.roles_view(st),
            "instances": self.list(st),
            "endpoints": st.endpoints,
            "operations": st.operations.iter().map(|o| &o.p).collect::<Vec<_>>(),
            "local_override": self.local_seen.status(&self.paths),
        })
    }

    /// Give the whole status to `tell`, then every object that has changed since it was last told, until `tell`
    /// or `go_on` says no.
    ///
    /// What is compared is the state, so there is no queue to run full: a client that reads slowly misses what
    /// came in between, and never what holds now.
    pub fn watch(&self, topics: &[Topic], go_on: &dyn Fn() -> bool, tell: &mut dyn FnMut(Told) -> bool) -> Result<(), ApiError> {
        struct WatchGuard<'a> {
            sup: &'a Supervisor,
            telemetry: bool,
            machine: bool,
        }
        impl Drop for WatchGuard<'_> {
            fn drop(&mut self) {
                if self.telemetry || self.machine {
                    let mut st = self.sup.lock();
                    if self.telemetry {
                        st.telemetry_watchers = st.telemetry_watchers.saturating_sub(1);
                    }
                    if self.machine {
                        st.machine_watchers = st.machine_watchers.saturating_sub(1);
                    }
                    self.sup.changed.notify_all();
                }
            }
        }

        let watch_telemetry = topics.contains(&Topic::Telemetry);
        let watch_machine = topics.contains(&Topic::Machine);
        let _guard = {
            let mut st = self.lock();
            st.open()?;
            if watch_telemetry {
                st.telemetry_watchers += 1;
            }
            if watch_machine {
                st.machine_watchers += 1;
            }
            self.changed.notify_all();
            WatchGuard { sup: self, telemetry: watch_telemetry, machine: watch_machine }
        };
        if watch_machine {
            self.refresh_host_if_needed(true, self.limits.machine_poll_watching);
        } else if watch_telemetry {
            self.refresh_host_if_needed(false, self.limits.telemetry_memory_poll);
        }

        let mut st = self.lock();
        st.open()?;
        // Only the topics included in `status` start in `had`. Explicit `telemetry` and `machine` objects
        // are not part of `status`, so any that exist are sent right after the initial `First(status)`.
        let status_topics: Vec<Topic> =
            topics.iter().copied().filter(|t| matches!(t, Topic::Role | Topic::Instance | Topic::Operation | Topic::Endpoint)).collect();
        let (mut had, first) = (self.objects(&st, &status_topics), self.status_of(&st));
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
            // The final component of an event ID is a sequence number, not a string sort key.
            let mut ordered: Vec<_> = now.iter().collect();
            if topics.contains(&Topic::Event) {
                ordered.sort_by_key(|((topic, id), _)| {
                    (
                        *topic,
                        if *topic == Topic::Event {
                            id.rsplit('-').next().and_then(|n| n.parse::<u64>().ok()).unwrap_or_default()
                        } else {
                            0
                        },
                    )
                });
            }
            for (key, v) in ordered {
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
                    all.insert((*topic, "roles".to_string()), self.roles_view(st));
                }
                Topic::Instance => all.extend(self.list(st).into_iter().map(|i| ((*topic, i.instance_id.clone()), json!(i)))),
                Topic::Operation => all.extend(st.operations.iter().map(|o| ((*topic, o.p.operation_id.clone()), json!(o.p)))),
                Topic::Endpoint => all.extend(st.endpoints.iter().map(|e| ((*topic, e.endpoint_id.clone()), json!(e)))),
                Topic::Telemetry => {
                    for i in st.instances.iter() {
                        all.insert((*topic, i.p.instance_id.clone()), json!(self.telemetry_view_for_instance(st, i)));
                    }
                    for e in &st.endpoints {
                        all.insert((*topic, e.endpoint_id.clone()), json!(self.telemetry_view_for_endpoint(st, e)));
                    }
                }
                Topic::Turn => {
                    for i in st.instances.iter() {
                        for (_, t) in &i.turns {
                            all.insert((*topic, t.request_id.clone()), json!(t));
                        }
                    }
                    for et in st.endpoint_telemetry.values() {
                        for (_, t) in &et.turns {
                            all.insert((*topic, t.request_id.clone()), json!(t));
                        }
                    }
                }
                Topic::Event => {
                    for i in st.instances.iter() {
                        for (_, ev) in &i.events {
                            all.insert((*topic, ev.event_id.clone()), json!(ev));
                        }
                    }
                    for et in st.endpoint_telemetry.values() {
                        for (_, ev) in &et.events {
                            all.insert((*topic, ev.event_id.clone()), json!(ev));
                        }
                    }
                }
                Topic::Machine => {
                    let active_pids = Self::local_pids(st);
                    all.insert((*topic, "machine".to_string()), json!(st.machine_tracker.machine_view(&active_pids)));
                }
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

    // ------------------------------------------------------------------- models

    /// Fetch a model into Runner's cache with `runner --pull`, held to the revision its accepted fit read and, when
    /// given, to the files it named. Only this asks for a pull: a fit never does.
    pub fn pull(self: &Arc<Self>, model: &str, revision: &str, files: Option<Vec<String>>) -> Result<Operation, ApiError> {
        self.pull_for(model, revision, files, false)
    }

    /// A pull, for a person or for a start that waits for it. The same pull that runs is joined.
    fn pull_for(self: &Arc<Self>, model: &str, revision: &str, files: Option<Vec<String>>, start: bool) -> Result<Operation, ApiError> {
        let spec = crate::hub::parse_spec(model)?;
        if !crate::hub::is_revision(revision) {
            let why = "revision: a pull is held to the revision its fit read, 40 hex as the fit's question names it";
            return Err(ApiError::new(Code::InvalidRequest, why).with("field", "revision"));
        }
        if let Some(f) = &files
            && (f.is_empty() || f.iter().any(|n| !crate::hub::safe_rfilename(n)))
        {
            return Err(ApiError::new(Code::InvalidRequest, "files: the files the fit's question names").with("field", "files"));
        }
        let (revision, target) = (revision.to_ascii_lowercase(), spec.target());
        let mut st = self.lock();
        st.open()?;
        // One pull of a repository at a time: two Runners would write the same files. The same request joins the
        // one that runs. Anything else waits until that one is over, also one that was cancelled and still ends
        // its Runner: its phase is over only when its worker is.
        let asked = (revision.clone(), files.clone());
        let of_repo = |t: &str| t.split(':').next().is_some_and(|r| r.eq_ignore_ascii_case(&spec.repo));
        if let Some(o) = st.operations.iter_mut().find(|o| o.p.kind == Kind::Pull && !o.p.phase.over() && of_repo(&o.p.target)) {
            if !o.cancel && o.p.target == target && o.pinned.as_ref() == Some(&asked) {
                if start {
                    o.waiters += 1;
                } else {
                    o.for_starts = false;
                }
                return Ok(o.p.clone());
            }
            let why = if o.cancel {
                format!("a pull of {} was cancelled and is still ending: {}", o.p.target, o.p.operation_id)
            } else {
                format!("another pull of {} runs: {}", o.p.target, o.p.operation_id)
            };
            return Err(ApiError::new(Code::Busy, why));
        }
        let p = self.enlist(&mut st, Kind::Pull, target, false);
        if let Some(o) = st.op(&p.operation_id) {
            o.pinned = Some(asked);
            (o.waiters, o.for_starts) = (usize::from(start), start);
        }
        drop(st);
        self.changed.notify_all();
        let (me, id) = (self.clone(), p.operation_id.clone());
        std::thread::spawn(move || {
            me.lock().phase(&id, Phase::Fetching);
            me.changed.notify_all();
            let cancel = || me.is_over() || me.lock().cancelled(&id);
            let result = me.pulled(&id, &spec, &revision, files.as_deref(), &cancel);
            let mut st = me.lock();
            let ended = result.map(|r| {
                if let Some(o) = st.op(&id) {
                    o.p.result = Some(r);
                }
                None
            });
            me.close(&mut st, &id, ended);
        });
        Ok(p)
    }

    /// The file a start of a Hub profile serves when it is not here: fetched by the pull that its accepted fit
    /// pins, or by the same one another start or a person began. The start shows the pull's progress meanwhile. A
    /// cancel of the start leaves the pull to whoever else waits for it, and takes back one that only starts asked
    /// for when no other start waits.
    fn fetch_for_start(self: &Arc<Self>, op: &str, target: &str, revision: &str, files: Vec<String>) -> Result<Value, ApiError> {
        let pull = self.pull_for(target, revision, Some(files), true)?;
        let id = pull.operation_id;
        let mut st = self.lock();
        st.phase(op, Phase::Fetching);
        if let Some(o) = st.op(op) {
            o.p.waiting_for = vec![id.clone()];
        }
        self.changed.notify_all();
        let leave = |st: &mut St, cancel: bool| {
            if let Some(o) = st.op(&id) {
                o.waiters = o.waiters.saturating_sub(1);
                if cancel && o.waiters == 0 && o.for_starts && !o.p.phase.over() {
                    o.cancel = true;
                }
            }
            if let Some(o) = st.op(op) {
                o.p.waiting_for.clear();
            }
        };
        loop {
            let seen = st.op(&id).map(|o| (o.p.phase, o.p.progress, o.p.result.clone(), o.p.error.clone()));
            match seen {
                None => {
                    leave(&mut st, false);
                    return Err(ApiError::new(Code::Internal, "the fetch ended, and what it found is no longer kept. Start it again"));
                }
                Some((phase, _, result, error)) if phase.over() => {
                    leave(&mut st, false);
                    return match (phase, result) {
                        (Phase::Done, Some(r)) => Ok(r),
                        _ => Err(error.unwrap_or_else(|| ApiError::new(Code::DownloadFailed, "the fetch ended without the model"))),
                    };
                }
                Some((_, progress, ..)) => {
                    if st.cancelled(op) {
                        leave(&mut st, true);
                        drop(st);
                        self.changed.notify_all();
                        return Err(cancelled());
                    }
                    if let Some(o) = st.op(op) {
                        o.p.progress = progress;
                    }
                }
            }
            st = self.wait(st, Duration::from_millis(200));
        }
    }

    fn pulled(
        &self,
        id: &str,
        spec: &crate::hub::Spec,
        revision: &str,
        files: Option<&[String]>,
        cancel: &dyn Fn() -> bool,
    ) -> Result<Value, ApiError> {
        use crate::pull;
        let env = self.env();
        let pinned = pull::pin(&self.outside.hub, env, &self.limits, spec, revision, files, cancel)?;
        if cancel() {
            return Err(cancelled());
        }
        let binary = self.next_start()?;
        setup::check_version(&binary, None, env, self.limits.version_timeout)?;
        let total = pull::listed_total(&pinned.parts);
        let tell = |done_bytes| {
            if let Some(o) = self.lock().op(id) {
                o.p.progress = Some(Progress { done_bytes, total_bytes: total });
            }
            self.changed.notify_all();
        };
        // Where Runner keeps it, as Runner says. If inventory fails, the pull watches the configured or default cache.
        if cancel() {
            return Err(cancelled());
        }
        let root = crate::fit::inventory(&self.paths, env, &self.limits, false).ok();
        let root = root.as_ref().and_then(|v| v["cache_root"].as_str()).map(std::path::Path::new);
        tell(root.map_or(0, |r| pull::done_bytes(r, spec, &pinned.parts)));
        let answer = pull::run(&binary, env, &self.limits, &pinned, root, cancel, &tell)?;
        let (result, size_only) = pull::verify(&pinned, &answer)?;
        if size_only {
            pull::still_there(&self.outside.hub, env, &self.limits, &pinned, cancel)?;
        }
        if let Some(all) = result["size_bytes"].as_u64() {
            tell(all);
        }
        Ok(result)
    }

    /// The earlier Runner, for a look: read only while no version is installed, since only then would a start take
    /// it, and read again only when the file looks different.
    fn earlier_seen(&self) -> Option<releases::Earlier> {
        if !releases::installed(&self.paths).is_empty() {
            return None;
        }
        let stamp = releases::earlier_stamp(&self.paths)?;
        let mut seen = self.earlier_seen.lock().unwrap_or_else(|e| e.into_inner());
        if let Some((had, earlier)) = seen.as_ref()
            && *had == stamp
        {
            return earlier.clone();
        }
        let earlier = releases::look_earlier(&self.outside.runner, &self.paths);
        *seen = Some((stamp, earlier.clone()));
        earlier
    }

    /// Before a start, a fit or a look at the cache asks which Runner it uses: with no version chosen or installed and
    /// none on the PATH, the earlier Runner is copied in when this program knows its bytes. What was chosen, installed
    /// or put on the PATH always comes first. Why it was not copied, when there is such a file.
    fn take_earlier(&self, env: &Env) -> Option<String> {
        let path = env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str());
        let open = || {
            setup::selected(&self.paths).trim().is_empty()
                && releases::installed(&self.paths).is_empty()
                && setup::select_binary(&self.paths, path).is_err()
        };
        if !open() {
            return None;
        }
        let _one = self.adopting.lock().unwrap_or_else(|e| e.into_inner());
        if !open() {
            return None;
        }
        match releases::adopt_earlier(&self.outside.runner, &self.paths, env, &self.limits) {
            Ok(None) => None,
            Ok(Some(version)) => {
                let from = releases::earlier_place(&self.paths);
                self.events.write("earlier_runner_copied", json!({"version": version, "from": from.to_string_lossy()}));
                self.changed.notify_all();
                None
            }
            Err(why) => Some(why),
        }
    }

    /// The Runner a start uses, after `take_earlier`, with its reason in a refusal.
    fn start_binary(&self, env: &Env) -> Result<PathBuf, ApiError> {
        let why = self.take_earlier(env);
        setup::select_binary(&self.paths, env.get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str())).map_err(|mut e| {
            if let Some(why) = why {
                e.message = format!("{}. {why}", e.message);
            }
            e
        })
    }

    fn next_start(&self) -> Result<PathBuf, ApiError> {
        setup::select_binary(&self.paths, self.env().get(std::ffi::OsStr::new("PATH")).map(|p| p.as_os_str()))
    }

    /// Only the private copy can run. A passive look can identify the release but cannot make that copy.
    fn earlier_notice(&self) -> Option<(String, String)> {
        let selected = setup::selected(&self.paths);
        if !selected.trim().is_empty() || self.next_start().is_ok() {
            return None;
        }
        let version = self.earlier_seen().filter(|e| e.usable)?.version?;
        let notice = format!(
            "The next start will copy in the earlier Runner {version}. To list models and check fit now, use the earlier Runner or run dojo runner models."
        );
        Some((version, notice))
    }

    pub fn versions(&self) -> Value {
        let selected = setup::selected(&self.paths).trim().to_string();
        let versions: Vec<_> = releases::installed(&self.paths)
            .into_iter()
            .map(|(version, binary)| json!({"version": version, "binary": binary.to_string_lossy(), "binary_checks": releases::checks_of(&self.paths, &binary)}))
            .collect();
        let next = self.next_start();
        // The earlier Runner counts only where a start would take it: nothing chosen, installed or on the PATH.
        let earlier = (selected.is_empty() && versions.is_empty() && next.is_err()).then(|| self.earlier_seen()).flatten();
        let error = match (next.as_ref().err(), &earlier) {
            // That start copies it in, and nothing is wrong yet.
            (Some(_), Some(e)) if e.usable => None,
            (Some(no), Some(e)) => {
                Some(ApiError { message: format!("{}. {}", no.message, e.reason.as_deref().unwrap_or("")), ..no.clone() })
            }
            (no, _) => no.cloned(),
        };
        json!({
            "versions": versions,
            "offers": releases::asset().map(|file| self.outside.runner.offers(file)).unwrap_or_default(),
            "selected": Some(selected).filter(|s| !s.is_empty()),
            "next_start": next.as_ref().ok().map(|p| p.to_string_lossy()),
            "error": error,
            "earlier": earlier,
        })
    }

    /// The newest release, asked for again when the last answer is older than `max_age`.
    pub fn version_check(&self, max_age: Duration) -> Result<Value, ApiError> {
        let file = self.paths.latest();
        let fresh = std::fs::symlink_metadata(&file)
            .and_then(|m| m.modified())
            .is_ok_and(|t| SystemTime::now().duration_since(t).is_ok_and(|age| age < max_age));
        let known = setup::read_own(&file).ok().filter(|_| fresh).and_then(|t| serde_json::from_slice::<Value>(&t).ok());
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
        let offer = releases::asset().and_then(|file| self.outside.runner.offers(file).into_iter().find(|o| v["version"] == o.version));
        v["built_in_digest"] = json!(offer.is_some());
        v["size_bytes"] = json!(offer.map(|o| o.size_bytes));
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
        let ep_health = if seen.as_ref().and_then(|s| s.server.as_deref()) == Some("runner") {
            probe::health(addr, self.limits.health_timeout).ok()
        } else {
            None
        };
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
        let id = self.id(&mut st, "e");
        let mut e = blank_endpoint(id.clone(), name, url);
        let mut et = EndpointTelemetry::default();
        look_with_telemetry(&mut e, &mut et, seen, ep_health);
        st.endpoints.push(e.clone());
        st.endpoint_telemetry.insert(id, et);
        self.sync_conditions(&mut st);
        self.save_or_say(&st);
        self.changed.notify_all();
        Ok(e)
    }

    pub fn endpoint_remove(&self, who: &str) -> Result<(), ApiError> {
        let mut st = self.lock();
        st.open()?;
        let roles = st.roles.get()?;
        if st.endpoints.iter().any(|e| (e.endpoint_id == who || e.name == who) && roles.uses_endpoint(&e.endpoint_id)) {
            return Err(ApiError::new(Code::Busy, "an active role refers to this endpoint"));
        }
        let removed_ids: Vec<String> =
            st.endpoints.iter().filter(|e| e.endpoint_id == who || e.name == who).map(|e| e.endpoint_id.clone()).collect();
        if removed_ids.is_empty() {
            return Err(ApiError::new(Code::NotFound, format!("no attached server {who}")));
        }
        st.endpoints.retain(|e| e.endpoint_id != who && e.name != who);
        for id in removed_ids {
            st.endpoint_telemetry.remove(&id);
        }
        self.save_or_say(&st);
        self.changed.notify_all();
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
                let addr = parse_url(&url).ok();
                let seen = addr.and_then(|a| probe::identify(a, self.limits.health_timeout));
                let ep_health = match (&addr, seen.as_ref().and_then(|s| s.server.as_deref())) {
                    (Some(a), Some("runner")) => probe::health(*a, self.limits.health_timeout).ok(),
                    _ => None,
                };
                {
                    let mut st = self.lock();
                    let st_ref = &mut *st;
                    if let Some(e) = st_ref.endpoints.iter_mut().find(|e| e.endpoint_id == id) {
                        let mut et = st_ref.endpoint_telemetry.remove(&id).unwrap_or_default();
                        look_with_telemetry(e, &mut et, seen, ep_health);
                        st_ref.endpoint_telemetry.insert(id, et);
                    }
                    self.sync_conditions(&mut st);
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
        // A download waits for nobody: an install, or a pull whose Runner and child are ended with their group.
        for o in st.operations.iter_mut().filter(|o| matches!(o.p.kind, Kind::Install | Kind::Pull | Kind::Switch)) {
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

fn look_with_telemetry(e: &mut Endpoint, et: &mut EndpointTelemetry, seen: Option<probe::Identity>, health: Option<Health>) {
    let ts = now();
    e.checked_at = Some(ts.clone());
    e.reachable = seen.is_some();
    // What was known of a server that is gone for the moment stays.
    if let Some(s) = seen {
        let is_runner = s.server.as_deref() == Some("runner");
        (e.server, e.runner_version, e.resident_model, e.context, e.slots) = (s.server, s.version, s.model, s.context, s.slots);
        let generation = health.as_ref().and_then(|h| h.load_generation);
        let replaced = et.pid != s.pid || !is_runner;
        if replaced || (generation.is_some() && et.load_generation != generation) {
            et.recent_turn_summaries.clear();
            et.footprint_bytes = None;
            et.live_slots.clear();
            et.busy_slots = None;
            et.active_requests = None;
        }
        if replaced || generation.is_some() {
            et.load_generation = generation;
        }
        et.pid = s.pid;
        et.tool_protocol = if is_runner && e.resident_model.is_some() { s.tool_protocol } else { None };
        if is_runner {
            et.caps_at = Some(ts.clone());
        }
        if let Some(h) = health {
            et.missed = 0;
            et.health_at = Some(ts);
            et.active_requests = h.active_requests;
            let raw_busy = h.active_requests.unwrap_or(h.requests.len() as u64).max(h.requests.len() as u64);
            et.busy_slots = Some(e.slots.map_or(raw_busy, |tot| raw_busy.min(tot)));
            et.live_slots = h.requests;
            et.footprint_bytes = h.phys_footprint_bytes.or(et.footprint_bytes);
        } else if is_runner {
            et.missed = et.missed.saturating_add(1);
        }
    } else {
        et.missed = et.missed.saturating_add(1);
        et.live_slots.clear();
        et.active_requests = None;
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

/// Acquired before spawning, released even when the caller disconnects during the request.
pub(crate) struct PendingRequest(Arc<Supervisor>);

impl Drop for PendingRequest {
    fn drop(&mut self) {
        let mut st = self.0.lock();
        st.detached -= 1;
        st.idle_since = None;
        self.0.changed.notify_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn differences_say_what_is_not_as_asked_and_compare_nothing_unknown_or_private() {
        let asked = json!({"source": "profile", "context": 8192, "kv": "q8", "slots": 2, "gpu": null});
        let eff = json!({"context": 4096, "slots": 2, "kv": "f16", "gpu": true, "gpu_layers": 22, "layers": 40, "device": "Card",
            "draft": {"requested": false, "active": false}, "batching": {"engaged": true}});
        let d = Supervisor::differences(&asked, &eff, Some(true));
        let fields: Vec<&str> = d.iter().filter_map(|x| x["field"].as_str()).collect();
        assert_eq!(fields, ["context", "kv", "gpu_layers"], "{d:?}");
        assert_eq!(d[2]["reason"], json!("22 of 40 layers on the GPU. Expect lower speed."));
        assert!(d.iter().all(|x| x["severity"] == "warning"));

        // On the CPU with a GPU here: a warning, unless the CPU was asked for or the GPU is not known.
        let cpu = json!({"context": 8192, "slots": 2, "kv": "q8", "gpu": false, "gpu_layers": 0, "device": "cpu"});
        assert_eq!(Supervisor::differences(&asked, &cpu, Some(true))[0]["field"], json!("device"));
        assert!(Supervisor::differences(&asked, &cpu, None).is_empty());
        assert!(Supervisor::differences(&json!({"gpu": "off", "slots": 2}), &cpu, Some(true)).is_empty());

        // A private value, auto and what one side does not know are never compared.
        let private = json!({"source": "override", "context": "(private)", "kv": "(private)", "slots": 1, "gpu": "(private)"});
        let any = json!({"context": 99, "slots": 1, "kv": "f16", "gpu": false, "device": "cpu"});
        assert!(Supervisor::differences(&private, &any, Some(true)).is_empty());
        assert!(Supervisor::differences(&json!({"kv": "auto", "slots": 1}), &any, None).is_empty());
        assert!(Supervisor::differences(&asked, &json!({}), Some(true)).is_empty());
    }

    /// No Hub: nothing here asks the real one by accident.
    fn nobody() -> crate::hub::Hub {
        crate::hub::Hub { base: "http://127.0.0.1:9".into() }
    }
    use std::process::Stdio;

    #[test]
    fn a_busy_pane_belongs_only_to_the_window_that_reported_it() {
        use std::io::{BufRead, BufReader, Write};
        use std::os::unix::net::UnixStream;
        let b = Bench::new();
        let connect = |conn_id| {
            let (request, reply) = UnixStream::pair().unwrap();
            request.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let sup = b.me.clone();
            sup.client_came();
            let job = std::thread::spawn(move || {
                let lost = crate::server::client(&sup, reply, conn_id);
                sup.client_left_conn(lost, conn_id);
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
        let (mut one, t1) = connect(1);
        let (mut two, t2) = connect(2);
        let snapshot = |name| json!({"busy":{"i-1":[name]}});
        let premature = ask(&mut one, "pane.use", snapshot("first"));
        let hello = ask(&mut one, "desktop.hello", json!({})) && ask(&mut two, "desktop.hello", json!({}));
        let sent = ask(&mut one, "pane.use", snapshot("first")) && ask(&mut two, "pane.use", snapshot("second"));
        let detail = json!({"pane_id":"pane-owned","pane_name":"busy","harness":"deshi","role":"primary","instance_id":"i-1","busy":true});
        let registered = ask(&mut one, "pane.use", detail.clone());
        let stolen = ask(&mut two, "pane.use", detail);
        let holds = Supervisor::effective_busy_panes(&b.me.lock(), b.at);
        let first = b.me.lock().instances[b.at].busy_panes.clone();
        let cleared = ask(&mut two, "pane.use", json!({"busy":{}}));
        let next = b.me.lock().instances[b.at].busy_panes.clone();
        drop(one);
        t1.join().unwrap();
        let last = Supervisor::effective_busy_panes(&b.me.lock(), b.at);
        let quit = ask(&mut two, "desktop.quit", json!({}));
        drop(two);
        t2.join().unwrap();
        assert!(!premature && hello && sent && cleared && quit);
        assert!(registered);
        assert!(!stolen);
        assert!(holds.iter().any(|name| name == "busy"));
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

    #[test]
    fn activity_restarts_the_idle_clock() {
        let b = Bench::new();
        b.me.lock().idle_since = Some(Instant::now());
        b.me.client_came();
        assert!(b.me.lock().idle_since.is_none());
        b.me.client_left(false);
        assert!(b.me.lock().idle_since.is_none());
    }

    #[test]
    fn disconnected_request_keeps_the_supervisor_alive() {
        let b = Bench::new();
        b.me.client_came();
        let request = b.me.request_started();
        b.me.client_left(false);
        assert_eq!(b.me.lock().detached, 1);
        drop(request);
        assert_eq!(b.me.lock().detached, 0);
    }

    #[test]
    fn paused_live_process_must_be_accounted_for_before_resume() {
        let b = Bench::new();
        let pause = Pause { since: now(), method: PauseMethod::Stop, port: None, release: None };
        b.me.lock().instances[b.at].p.pause = Some(pause);
        for local in [false, true] {
            b.me.lock().instances[b.at].serves_local = local;
            assert_eq!(b.me.resume("a", StartedBy::Cli).unwrap_err().code, Code::Busy);
            b.me.lock().instances[b.at].orphan = Some(Held::refused());
            assert_eq!(b.me.resume("a", StartedBy::Cli).unwrap_err().code, Code::Orphan);
            b.me.lock().instances[b.at].orphan = None;
        }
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
            let outside = Outside {
                runner: none,
                around: Env::new(),
                memory: MemoryProbe::none(),
                host: crate::telemetry::HostProbe::none(),
                hub: nobody(),
            };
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
                    requests: vec![],
                };
                b.me.apply(
                    b.at,
                    Instant::now(),
                    Ok(h),
                    Some(Capabilities {
                        pid: None,
                        version: None,
                        resident: None,
                        slots: None,
                        context: None,
                        tool_protocol: None,
                        running: Value::Null,
                    }),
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

    #[cfg(target_os = "macos")]
    #[test]
    fn pause_can_measure_available_unified_memory() {
        assert!(read_real_memory(None).ram_available_bytes.is_some());
    }

    #[test]
    fn an_attached_reload_forgets_the_previous_models_condition_samples() {
        let mut ep = blank_endpoint("e".into(), "test".into(), "http://127.0.0.1:8080".into());
        let mut et = EndpointTelemetry::default();
        let sample = |e: &mut Endpoint, t: &mut EndpointTelemetry, generation| {
            let seen = probe::Identity {
                server: Some("runner".into()),
                pid: Some(7),
                version: None,
                model: Some("m".into()),
                context: None,
                slots: None,
                tool_protocol: None,
            };
            let health = Health {
                ok: true,
                resident: Resident::Loaded("m".into()),
                active_requests: Some(0),
                load_generation: Some(generation),
                loading: false,
                rss_bytes: None,
                phys_footprint_bytes: None,
                requests: vec![],
            };
            look_with_telemetry(e, t, Some(seen), Some(health));
        };
        sample(&mut ep, &mut et, 1);
        et.recent_turn_summaries.push_back(crate::telemetry::TurnDecodeSummary {
            load_generation: Some(1),
            decode_tokens: 32,
            decode_tok_s: None,
            major_page_faults: true,
        });
        sample(&mut ep, &mut et, 1);
        assert_eq!(et.recent_turn_summaries.len(), 1);
        sample(&mut ep, &mut et, 2);
        assert!(et.recent_turn_summaries.is_empty());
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

    #[test]
    fn telemetry_watch_adaptive_polling_and_non_runner_endpoints_make_no_unwatched_queries_or_fake_zeros() {
        use crate::telemetry::{
            FieldReading, GpuDriverSample, HostProbe, HostQuery, HostSample, MeasurementState, TelemetryResponse, TelemetryView,
            parse_nvidia_smi_output,
        };
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};

        let dir = tempfile::tempdir().unwrap();
        let paths = Paths { runner: dir.path().join("runner"), run: dir.path().join("run") };
        paths.prepare().unwrap();

        let calls = Arc::new(Mutex::new(Vec::<HostQuery>::new()));
        let tick = Arc::new(AtomicUsize::new(0));
        let calls_probe = calls.clone();
        let tick_probe = tick.clone();
        let host = HostProbe::from_fn(move |q| {
            calls_probe.lock().unwrap().push(q.clone());
            let n = tick_probe.fetch_add(1, SeqCst);
            let gpu_csv =
                if q.full_gpu { "0, GPU-1, Test Card, 16384, 8192, 50, 25, 110.0, 180.0, 58" } else { "0, GPU-1, Test Card, 16384, 8192" };
            let pid = q.pids.first().copied().unwrap_or(4242);
            let apps_csv = format!("GPU-1, {pid}, 6144");
            let cards = parse_nvidia_smi_output(gpu_csv, Some(&apps_csv), q.full_gpu).unwrap();
            HostSample {
                at: format!("2026-12-18T12:10:{:02}.000Z", n % 60),
                gpu: GpuDriverSample::Cards(cards),
                ram_total_bytes: FieldReading::Measured(64 * 1024 * 1024 * 1024),
                ram_available_bytes: FieldReading::Measured(40 * 1024 * 1024 * 1024),
                load_1m: FieldReading::Measured(1.0),
                cores: FieldReading::Measured(16),
                processes: BTreeMap::new(),
            }
        });
        let limits = Limits {
            machine_poll_watching: Duration::from_millis(80),
            telemetry_memory_poll: Duration::from_millis(120),
            ..Limits::default()
        };
        let none_src = Source { base: "http://127.0.0.1:9".into(), repository: "owner/runner".into(), digests: Default::default() };
        let outside = Outside { runner: none_src, around: Env::new(), memory: MemoryProbe::none(), host, hub: nobody() };
        let sup = Supervisor::new(paths, "/no/program".into(), limits, outside);

        let child = process::spawn(process::bare("sleep").arg("60")).unwrap();
        let child_pid = child.id();
        let at = {
            let mut st = sup.lock();
            let mut inst = Inst::new("i-1".into(), "coder", StartedBy::Cli);
            (inst.p.state, inst.p.pid, inst.child) = (State::Serving, Some(child_pid), Some(child));
            inst.p.slots = Some(2);
            inst.p.active_requests = Some(1);
            inst.last_busy_slots = Some(1);
            inst.last_health_at = Some("2026-12-18T12:10:00.000Z".into());
            inst.last_caps_at = Some("2026-12-18T12:09:50.000Z".into());
            inst.live_slots =
                vec![probe::LiveSlot { slot: 0, phase: "prefill".into(), prompt_tokens: 12_000, prompt_done: 2_000, generated: 0 }];
            let at = st.instances.add(inst);

            // Attached non-Runner endpoint (`server: Some("vllm")`, no slots/health).
            let mut ep = blank_endpoint("e-1".into(), "other-server".into(), "http://127.0.0.1:9000".into());
            ep.reachable = true;
            ep.server = Some("vllm".into());
            ep.checked_at = Some("2026-12-18T12:10:00.000Z".into());
            st.endpoints.push(ep);
            sup.sync_conditions(&mut st);
            at
        };

        // 1. With no watcher of `telemetry` or `machine`, background housekeeping makes ZERO host/driver queries!
        std::thread::sleep(Duration::from_millis(260));
        assert_eq!(calls.lock().unwrap().len(), 0, "unwatched supervisor must not query host or GPU driver");

        // 2. Default `watch` (`[Role, Instance, Operation, Endpoint]`) emits neither `telemetry` nor `machine` and queries nothing.
        let mut default_events = Vec::new();
        sup.watch(&[Topic::Role, Topic::Instance, Topic::Operation, Topic::Endpoint], &|| false, &mut |told| {
            default_events.push(told);
            true
        })
        .unwrap();
        assert_eq!(default_events.len(), 1);
        assert!(matches!(default_events[0], Told::First(_)));
        assert_eq!(calls.lock().unwrap().len(), 0);

        // 3. `watch` with `[Telemetry]` queries memory-only (`full_gpu == false`), sends existing objects right after `status`,
        //    ignores `at`-only refreshes, and emits `stale` after 3 missed polls while keeping the last value and `at`.
        let stop_watch = Arc::new(AtomicBool::new(false));
        let seen_telemetry = Arc::new(Mutex::new(Vec::<TelemetryView>::new()));
        let (sup_w, stop_w, seen_w) = (sup.clone(), stop_watch.clone(), seen_telemetry.clone());
        let watcher = std::thread::spawn(move || {
            let mut saw_first = false;
            sup_w
                .watch(&[Topic::Telemetry], &|| !stop_w.load(SeqCst), &mut |told| match told {
                    Told::First(_) => {
                        saw_first = true;
                        true
                    }
                    Told::Changed(Topic::Telemetry, v) => {
                        assert!(saw_first, "initial telemetry must follow First(status)");
                        let tv: TelemetryView = serde_json::from_value(v).unwrap();
                        if tv.instance_id.as_deref() == Some("i-1") {
                            seen_w.lock().unwrap().push(tv);
                        }
                        true
                    }
                    _ => true,
                })
                .unwrap();
        });

        let wait_until = |pred: &dyn Fn() -> bool| {
            let deadline = Instant::now() + Duration::from_secs(3);
            while !pred() {
                assert!(Instant::now() < deadline, "timed out waiting in telemetry watch test");
                std::thread::sleep(Duration::from_millis(10));
            }
        };
        wait_until(&|| !seen_telemetry.lock().unwrap().is_empty());
        assert!(calls.lock().unwrap().iter().all(|q| !q.full_gpu), "telemetry-only watch must not run detailed GPU queries");

        // Wait across two memory-only ticks where values do not change (only `at` advances): no duplicate event!
        std::thread::sleep(Duration::from_millis(260));
        assert_eq!(seen_telemetry.lock().unwrap().len(), 1, "advancing `at` alone must not emit duplicate telemetry events");

        // 3 missed polls -> transitions to `not_answering` and `stale` while preserving `busy == 1` and `2026-12-18T12:10:00.000Z`.
        sup.silent(at);
        sup.silent(at);
        sup.silent(at);
        wait_until(&|| seen_telemetry.lock().unwrap().len() >= 2);
        {
            let got = seen_telemetry.lock().unwrap();
            let stale_view = got.last().unwrap();
            assert_eq!(stale_view.condition.code, "not_answering");
            assert_eq!(stale_view.slots.busy.state, MeasurementState::Stale);
            assert_eq!(stale_view.slots.busy.value, Some(1));
            assert_eq!(stale_view.slots.busy.at.as_deref(), Some("2026-12-18T12:10:00.000Z"));
        }

        stop_watch.store(true, SeqCst);
        sup.changed.notify_all();
        watcher.join().unwrap();

        // 4. Direct `telemetry_get` (`top`) takes a full GPU reading (`full_gpu == true`) and reports non-Runner endpoints with no fake zeros.
        let all_json = sup.telemetry_get(None, None).unwrap();
        let parsed: TelemetryResponse = serde_json::from_value(all_json).unwrap();
        assert_eq!(parsed.telemetry.len(), 2);
        assert!(calls.lock().unwrap().iter().any(|q| q.full_gpu));
        assert_eq!(parsed.machine.gpus[0].utilization_pct.value, Some(50.0));

        let non_runner = parsed.telemetry.iter().find(|t| t.endpoint_id.as_deref() == Some("e-1")).unwrap();
        assert_eq!(non_runner.slots.total.state, MeasurementState::Unavailable);
        assert_eq!(non_runner.slots.total.value, None);
        assert_eq!(non_runner.slots.busy.state, MeasurementState::Unavailable);
        assert_eq!(non_runner.slots.busy.value, None);
        assert_eq!(non_runner.activity.slots_total, None);
        assert_eq!(non_runner.activity.slots_busy, None);
        assert_eq!(non_runner.activity.unclaimed_slots, None);
        assert_eq!(non_runner.memory.bars[0].this_runner.state, MeasurementState::Unavailable);
        assert_eq!(non_runner.memory.bars[0].this_runner.value, None);

        // 5. Idle unload captures `memory.release` with `cause: "idle_unload"` from the last loaded reading.
        sup.apply(
            at,
            Instant::now(),
            Ok(Health {
                ok: true,
                resident: Resident::Loaded("coder.gguf".into()),
                active_requests: Some(0),
                load_generation: Some(1),
                loading: false,
                rss_bytes: Some(8 * 1024 * 1024 * 1024),
                phys_footprint_bytes: None,
                requests: vec![],
            }),
            None,
        );
        sup.apply(
            at,
            Instant::now(),
            Ok(Health {
                ok: true,
                resident: Resident::Unloaded,
                active_requests: Some(0),
                load_generation: Some(1),
                loading: false,
                rss_bytes: Some(128 * 1024 * 1024),
                phys_footprint_bytes: None,
                requests: vec![],
            }),
            None,
        );
        let unloaded: TelemetryResponse = serde_json::from_value(sup.telemetry_get(Some("coder"), None).unwrap()).unwrap();
        assert_eq!(unloaded.telemetry[0].condition.code, "unloaded");
        let rel = unloaded.telemetry[0].memory.release.as_ref().expect("idle unload release");
        assert_eq!(rel.cause, crate::telemetry::ReleaseCause::IdleUnload);
        assert_eq!(rel.release.released_bytes, Some(6144 * 1024 * 1024));

        // Cleanup child and supervisor.
        if let Some(mut c) = sup.lock().instances[at].child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        sup.end();
    }

    #[test]
    fn pane_use_connection_drop_two_phase_turns_slot_attribution_bounded_eviction_and_events_work_end_to_end() {
        use crate::roles::{Harness, Role};
        use crate::telemetry::{
            EventListResponse, PaneUseParams, ReliabilityEventView, TelemetryResponse, TurnListResponse, TurnReportParams, TurnView,
        };
        use std::sync::atomic::{AtomicBool, Ordering::SeqCst};

        let b = Bench::new();
        {
            let mut st = b.me.lock();
            let i = &mut st.instances[b.at];
            i.p.slots = Some(2);
            i.p.context = Some(32_768);
            i.p.active_requests = Some(1);
            i.last_busy_slots = Some(1);
            i.load_generation = Some(1);
            i.last_health_at = Some("2026-12-18T12:20:00.000Z".into());
            i.live_slots = vec![probe::LiveSlot { slot: 0, phase: "generate".into(), prompt_tokens: 512, prompt_done: 512, generated: 40 }];
            b.me.sync_conditions(&mut st);
        }

        // 0. Unregistered `pane_id` in `turn.report` is refused with `Code::NotFound`.
        let unregistered: TurnReportParams = serde_json::from_value(json!({
            "pane_id": "unknown-pane",
            "request_id": "dojo-p1-0001",
            "sent_at": "2026-12-18T12:20:01.000Z"
        }))
        .unwrap();
        assert_eq!(b.me.turn_report(unregistered).unwrap_err().code, Code::NotFound);

        // 1. Before any Dojo pane reports a turn, 1 busy slot -> `unclaimed_slots == Some(1)`.
        let t0: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(t0.telemetry[0].activity.unclaimed_slots, Some(1));

        // 2. Register `pane-1` on connection 11 with `busy: true` and `pane-2` on connection 22, plus legacy `set_busy_panes`.
        b.me.client_came();
        b.me.client_came();
        b.me.set_busy_panes("a", vec!["legacy-pane".into()]).unwrap();
        b.me.pane_use(
            11,
            PaneUseParams {
                pane_id: "pane-1".into(),
                pane_name: "pi-1".into(),
                harness: Harness::Pi,
                role: Role::Primary,
                instance_id: Some("a".into()),
                endpoint_id: None,
                busy: true,
            },
        )
        .unwrap();
        b.me.pane_use(
            22,
            PaneUseParams {
                pane_id: "pane-2".into(),
                pane_name: "deshi-1".into(),
                harness: Harness::Deshi,
                role: Role::Helper,
                instance_id: Some("a".into()),
                endpoint_id: None,
                busy: false,
            },
        )
        .unwrap();
        assert_eq!(Supervisor::effective_busy_panes(&b.me.lock(), b.at), vec!["legacy-pane".to_string(), "pi-1".to_string()]);

        let status = b.me.status().unwrap();
        assert_eq!(status["instances"][0]["bound_panes"], json!(["deshi-1", "pi-1"]));
        assert_eq!(status["instances"][0]["busy_panes"], json!(["legacy-pane", "pi-1"]));

        // 3. One open request + 1 busy slot -> `slot == Some(0)` attributed to `pi-1` (`unclaimed_slots == Some(0)`).
        b.me.turn_report(
            serde_json::from_value(json!({
                "pane_id": "pane-1",
                "request_id": "dojo-pi-1-0001",
                "session_id": "s-1",
                "sent_at": "2026-12-18T12:20:01.000Z"
            }))
            .unwrap(),
        )
        .unwrap();
        let t1: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(t1.telemetry[0].activity.unclaimed_slots, Some(0));
        assert_eq!(t1.telemetry[0].activity.panes.len(), 1);
        assert_eq!(t1.telemetry[0].activity.panes[0].slot, Some(0));

        b.me.lock().instances[b.at].missed = b.me.limits.missed_polls;
        let stale: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(stale.telemetry[0].slots.busy.value, Some(1));
        assert!(stale.telemetry[0].live.is_empty());
        assert_eq!(stale.telemetry[0].activity.panes[0].slot, None);
        assert_eq!(stale.telemetry[0].activity.unclaimed_slots, None);
        b.me.lock().instances[b.at].missed = 0;

        // 4. Two open requests + 1 busy slot -> ambiguous attribution (`slot == None` on both)!
        b.me.turn_report(
            serde_json::from_value(json!({
                "pane_id": "pane-2",
                "request_id": "dojo-deshi-1-0001",
                "session_id": "s-2",
                "sent_at": "2026-12-18T12:20:02.000Z"
            }))
            .unwrap(),
        )
        .unwrap();
        let t2: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(t2.telemetry[0].activity.panes.len(), 2);
        assert!(t2.telemetry[0].activity.panes.iter().all(|p| p.slot.is_none()));

        // 5. All 2 slots busy + 3rd open request -> `condition.code == "waiting_for_slot"`.
        {
            let mut st = b.me.lock();
            st.instances[b.at].last_busy_slots = Some(2);
            st.instances[b.at].p.active_requests = Some(2);
            b.me.sync_conditions(&mut st);
        }
        b.me.pane_use(
            22,
            PaneUseParams {
                pane_id: "pane-3".into(),
                pane_name: "pi-3".into(),
                harness: Harness::Pi,
                role: Role::Primary,
                instance_id: Some("a".into()),
                endpoint_id: None,
                busy: true,
            },
        )
        .unwrap();
        b.me.turn_report(
            serde_json::from_value(json!({
                "pane_id": "pane-3",
                "request_id": "dojo-pi-3-0001",
                "sent_at": "2026-12-18T12:20:03.000Z"
            }))
            .unwrap(),
        )
        .unwrap();
        let t3: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(t3.telemetry[0].condition.code, "waiting_for_slot");
        assert_eq!(t3.telemetry[0].condition.message, "1 turn waits for a slot");

        // 6. Connection 22 drops (`client_left_conn(false, 22)`): `pane-2` and `pane-3` and their open requests vanish!
        b.me.client_left_conn(false, 22);
        let t4: TelemetryResponse = serde_json::from_value(b.me.telemetry_get(Some("a"), None).unwrap()).unwrap();
        assert_eq!(t4.telemetry[0].open_requests.len(), 1);
        assert_eq!(t4.telemetry[0].open_requests[0].pane_name, "pi-1");

        // 7. Complete `dojo-pi-1-0001` with `low_confidence`, verify duplicate report idempotency,
        //    and verify follow-up `held_by_harness: true` updates the event in place!
        let finish_rep: TurnReportParams = serde_json::from_value(json!({
            "pane_id": "pane-1",
            "request_id": "dojo-pi-1-0001",
            "ended_at": "2026-12-18T12:20:05.000Z",
            "finish_reason": "stop",
            "runner_telemetry": {
                "prompt_cached_tokens": 400,
                "prompt_eval_tokens": 112,
                "generation_seconds": 1.0,
                "generation_tok_s": 40.0,
                "prompt_reuse": "extended",
                "decision": {"confirm_below": 0.90, "decisions": 10, "min_chosen_prob": 0.75, "needs_confirmation": true}
            }
        }))
        .unwrap();
        b.me.turn_report(finish_rep.clone()).unwrap();
        b.me.turn_report(finish_rep).unwrap();
        let listed: TurnListResponse = serde_json::from_value(b.me.turn_list(Some("a"), None, None).unwrap()).unwrap();
        assert_eq!(listed.turns.len(), 1, "duplicate request_id must be stored once");

        let ev_before: EventListResponse = serde_json::from_value(b.me.event_list(Some("a"), None, None).unwrap()).unwrap();
        assert_eq!(ev_before.events.len(), 1);
        assert_eq!(ev_before.events[0].held_by_harness, None);

        b.me.turn_report(
            serde_json::from_value(json!({
                "pane_id": "pane-1",
                "request_id": "dojo-pi-1-0001",
                "ended_at": "2026-12-18T12:20:05.000Z",
                "harness": {"held_by_harness": true}
            }))
            .unwrap(),
        )
        .unwrap();
        let ev_after: EventListResponse = serde_json::from_value(b.me.event_list(Some("a"), None, None).unwrap()).unwrap();
        assert_eq!(ev_after.events.len(), 1);
        assert_eq!(ev_after.events[0].held_by_harness, Some(true));

        // 8. Start a `watch` on `[Turn, Event]`: existing turn & event arrive immediately after `status`,
        //    and pushing 1,000 turns (each emitting an event) caps `turns` at 60 and `events` at 200 while emitting `removed`!
        let stop_w = Arc::new(AtomicBool::new(false));
        let removed_turns = Arc::new(Mutex::new(Vec::<String>::new()));
        let removed_events = Arc::new(Mutex::new(Vec::<String>::new()));
        let initial_turns = Arc::new(Mutex::new(Vec::<TurnView>::new()));
        let initial_events = Arc::new(Mutex::new(Vec::<ReliabilityEventView>::new()));
        let (me_w, stop_wc, rt_c, re_c, it_c, ie_c) =
            (b.me.clone(), stop_w.clone(), removed_turns.clone(), removed_events.clone(), initial_turns.clone(), initial_events.clone());
        let watch_handle = std::thread::spawn(move || {
            me_w.watch(&[Topic::Turn, Topic::Event], &|| !stop_wc.load(SeqCst), &mut |told| match told {
                Told::Changed(Topic::Turn, v) => {
                    it_c.lock().unwrap().push(serde_json::from_value(v).unwrap());
                    true
                }
                Told::Changed(Topic::Event, v) => {
                    ie_c.lock().unwrap().push(serde_json::from_value(v).unwrap());
                    true
                }
                Told::Removed(Topic::Turn, id) => {
                    rt_c.lock().unwrap().push(id);
                    true
                }
                Told::Removed(Topic::Event, id) => {
                    re_c.lock().unwrap().push(id);
                    true
                }
                _ => true,
            })
            .unwrap();
        });

        b.within_5_s("initial turn and event delivered", || {
            !initial_turns.lock().unwrap().is_empty() && !initial_events.lock().unwrap().is_empty()
        });

        // Push 1,000 second-phase-only turns (each with `budget_closed` so 1,000 events are also generated).
        for n in 2..=1_001_u64 {
            b.me.turn_report(
                serde_json::from_value(json!({
                    "pane_id": "pane-1",
                    "request_id": format!("dojo-pi-1-{n:04}"),
                    "session_id": "s-1",
                    "ended_at": "2026-12-18T12:25:00.000Z",
                    "finish_reason": "stop",
                    "runner_telemetry": {
                        "prompt_cached_tokens": 1000,
                        "prompt_eval_tokens": 50,
                        "generation_seconds": 1.0,
                        "generation_tok_s": 35.0,
                        "reasoning_budget": {"max_tokens": 500, "tokens": 500, "forced_close": true}
                    }
                }))
                .unwrap(),
            )
            .unwrap();
        }

        let capped_turns: TurnListResponse = serde_json::from_value(b.me.turn_list(Some("a"), None, Some(500)).unwrap()).unwrap();
        assert_eq!(capped_turns.turns.len(), crate::limits::TURNS_KEPT);
        assert_eq!(capped_turns.turns[0].request_id, "dojo-pi-1-1001", "turn.list must be newest first");
        assert_eq!(capped_turns.turns[59].request_id, "dojo-pi-1-0942");

        let default_turns: TurnListResponse = serde_json::from_value(b.me.turn_list(Some("a"), None, None).unwrap()).unwrap();
        assert_eq!(default_turns.turns.len(), crate::limits::LIST_LIMIT_DEFAULT);

        let capped_events: EventListResponse = serde_json::from_value(b.me.event_list(Some("a"), None, Some(500)).unwrap()).unwrap();
        assert_eq!(capped_events.events.len(), crate::limits::EVENTS_KEPT);

        b.within_5_s("eviction removed events delivered", || {
            !removed_turns.lock().unwrap().is_empty() && !removed_events.lock().unwrap().is_empty()
        });

        stop_w.store(true, SeqCst);
        b.me.changed.notify_all();
        watch_handle.join().unwrap();
        b.me.pane_release(11, "pane-1").unwrap();
        b.me.client_left_conn(false, 11);
    }

    #[test]
    fn concurrent_host_samples_coalesce_to_one_read_and_blocked_probe_never_delays_desktop_loss() {
        use crate::telemetry::{FieldReading, GpuDriverSample, HostProbe, HostSample, parse_nvidia_smi_output};
        use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};

        let dir = tempfile::tempdir().unwrap();
        let paths = Paths { runner: dir.path().join("runner"), run: dir.path().join("run") };
        paths.prepare().unwrap();

        let probe_calls = Arc::new(AtomicUsize::new(0));
        let release = Arc::new((Mutex::new(false), Condvar::new()));
        let calls_c = probe_calls.clone();
        let rel_c = release.clone();
        let host = HostProbe::from_fn(move |q| {
            calls_c.fetch_add(1, SeqCst);
            let (mu, cv) = &*rel_c;
            let mut open = mu.lock().unwrap();
            while !*open {
                open = cv.wait(open).unwrap();
            }
            let gpu_csv = if q.full_gpu {
                "0, GPU-COAL, Mock Card, 16384, 4096, 33, 12, 90.0, 180.0, 51"
            } else {
                "0, GPU-COAL, Mock Card, 16384, 4096"
            };
            let cards = parse_nvidia_smi_output(gpu_csv, None, q.full_gpu).unwrap();
            HostSample {
                at: "2026-12-18T13:15:00.000Z".into(),
                gpu: GpuDriverSample::Cards(cards),
                ram_total_bytes: FieldReading::Measured(64 * 1024 * 1024 * 1024),
                ram_available_bytes: FieldReading::Measured(48 * 1024 * 1024 * 1024),
                load_1m: FieldReading::Measured(0.8),
                cores: FieldReading::Measured(16),
                processes: BTreeMap::new(),
            }
        });

        let limits = Limits {
            desktop_grace: Duration::from_millis(80),
            machine_poll_watching: Duration::from_secs(2),
            telemetry_memory_poll: Duration::from_secs(10),
            ..Limits::default()
        };
        let none_src = Source { base: "http://127.0.0.1:9".into(), repository: "owner/runner".into(), digests: Default::default() };
        let outside = Outside { runner: none_src, around: Env::new(), memory: MemoryProbe::none(), host, hub: nobody() };
        let sup = Supervisor::new(paths.clone(), "/no/program".into(), limits, outside);

        let child = process::spawn(process::bare("sleep").arg("60")).unwrap();
        let pid = child.id();
        let at = {
            let mut st = sup.lock();
            let mut inst = Inst::new("i-1".into(), "desk", StartedBy::Desktop);
            (inst.p.state, inst.p.pid, inst.child) = (State::Serving, Some(pid), Some(child));
            inst.p.active_requests = Some(1);
            st.instances.add(inst)
        };

        // Spawn a `machine` watcher + 4 concurrent `telemetry_get` requests while `HostProbe` is blocked!
        let stop_watch = Arc::new(AtomicBool::new(false));
        let (sup_w, stop_wc) = (sup.clone(), stop_watch.clone());
        let watch_t = std::thread::spawn(move || {
            sup_w.watch(&[Topic::Machine, Topic::Telemetry], &|| !stop_wc.load(SeqCst), &mut |_| true).unwrap();
        });
        let mut getters = Vec::new();
        for _ in 0..4 {
            let s = sup.clone();
            getters.push(std::thread::spawn(move || s.telemetry_get(None, None).unwrap()));
        }

        let wait_until = |what: &str, pred: &dyn Fn() -> bool| {
            let deadline = Instant::now() + Duration::from_secs(2);
            while !pred() {
                assert!(Instant::now() < deadline, "timed out: {what}");
                std::thread::sleep(Duration::from_millis(10));
            }
        };
        wait_until("first probe entered", &|| probe_calls.load(SeqCst) >= 1);
        // Give all concurrent callers and background pollers time to hit `refresh_host_if_needed`.
        std::thread::sleep(Duration::from_millis(120));
        assert_eq!(probe_calls.load(SeqCst), 1, "concurrent telemetry.get, watch, and poller must coalesce into 1 host read");

        // While the host probe is STILL blocked, simulate a desktop disconnect and verify `desktop_lost` fires on schedule!
        sup.client_came();
        sup.desktop_came();
        sup.client_left(true);
        wait_until("desktop_lost fires while host probe is blocked", &|| {
            sup.lock().desktop.is_none()
                && std::fs::read_to_string(paths.logs().join("events.jsonl")).unwrap_or_default().contains("desktop_lost")
        });
        assert_eq!(probe_calls.load(SeqCst), 1, "still blocked on the single host read while desktop_lost ran");

        // Release the blocked host probe: all 4 `telemetry_get` callers complete and share that 1 read!
        {
            let (mu, cv) = &*release;
            *mu.lock().unwrap() = true;
            cv.notify_all();
        }
        for g in getters {
            let res = g.join().unwrap();
            assert_eq!(res["machine"]["gpus"][0]["utilization_pct"]["value"], json!(33.0));
        }
        assert_eq!(probe_calls.load(SeqCst), 1, "all coalesced callers shared the single probe");

        stop_watch.store(true, SeqCst);
        sup.changed.notify_all();
        watch_t.join().unwrap();

        if let Some(mut c) = sup.lock().instances[at].child.take() {
            let _ = c.kill();
            let _ = c.wait();
        }
        sup.end();
    }
}
