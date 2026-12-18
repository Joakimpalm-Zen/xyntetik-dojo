//! The JSON contract: the envelope, the objects and the codes. A value that is not
//! known is null, never 0 and never left out. Fields and codes are added within v1 and never renamed.
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};
use std::time::{SystemTime, UNIX_EPOCH};

pub const SCHEMA: &str = "dojo.runner.v1";
pub const PROTOCOL: u32 = 1;

/// Why a request was refused or an instance failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Code {
    NoBinary,
    BinaryTooOld,
    ChecksumMismatch,
    NotInChecksums,
    CpuUnsupported,
    PortInUse,
    ExitedAtStart,
    Exited,
    Killed,
    GpuFailed,
    Orphan,
    DrainTimeout,
    Busy,
    NotManaged,
    NotFound,
    /// Runner has no release for this machine.
    HostUnsupported,
    ProtocolMismatch,
    Cancelled,
    Internal,
    ProfileInvalid,
    ProfileConflict,
    ProfileInUse,
    RoleConflict,
    RoleNotSet,
    Unreachable,
    ModelNotFound,
    // Added while this was built. The design had no word for these.
    InvalidRequest,
    SupervisorEnded,
    DownloadFailed,
    InstancePaused,
    RolePaused,
    NothingToYield,
    UnsupportedSchema,
    DoesNotFit,
    /// The local override is there and cannot be served. Nothing is served in its place.
    OverrideInvalid,
    /// The repository is no longer what the fit that was accepted read: another revision, or other files.
    ModelChanged,
    /// A field asks for what Runner cannot do with this model or on this computer, which it would otherwise do
    /// without in silence. The detail `field` names it.
    OptionUnavailable,
    /// A fetch held some part to its size only, as the Hub gives no digest for it. Nothing is started on that.
    ModelUnverified,
}

impl Code {
    /// The word on the wire.
    pub fn word(self) -> String {
        match serde_json::to_value(self) {
            Ok(Value::String(s)) => s,
            _ => "internal".into(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ApiError {
    pub code: Code,
    pub message: String,
    pub retryable: bool,
    pub details: Map<String, Value>,
}

impl ApiError {
    pub fn new(code: Code, message: impl Into<String>) -> Self {
        Self { code, message: message.into(), retryable: false, details: Map::new() }
    }
    pub fn retryable(mut self) -> Self {
        self.retryable = true;
        self
    }
    pub fn with(mut self, key: &str, value: impl Into<Value>) -> Self {
        self.details.insert(key.into(), value.into());
        self
    }
    pub fn internal(what: &str, e: impl std::fmt::Display) -> Self {
        Self::new(Code::Internal, format!("{what}: {e}"))
    }
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{}: {}", self.code.word(), self.message)
    }
}

/// One answer, on the socket and on the command line.
pub fn answer(id: Option<&str>, result: &Result<Value, ApiError>) -> Value {
    match result {
        Ok(v) => json!({"schema": SCHEMA, "id": id, "ok": true, "result": v}),
        Err(e) => json!({"schema": SCHEMA, "id": id, "ok": false, "error": e}),
    }
}

/// One message of a stream, such as `watch`. It names the request it belongs to, and `seq` counts that
/// request's events from 1.
pub fn event(id: Option<&str>, name: &str, seq: u64, data: Value) -> Value {
    json!({"schema": SCHEMA, "id": id, "event": name, "seq": seq, "data": data})
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum State {
    Stopped,
    Starting,
    Serving,
    Unloaded,
    /// It loads the model again, after an unload. It answers, unlike one that is starting.
    Loading,
    Draining,
    Stopping,
    Failed,
}

impl State {
    /// The server answers and takes requests.
    pub fn answers(self) -> bool {
        matches!(self, State::Serving | State::Unloaded | State::Loading)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StartedBy {
    Desktop,
    Cli,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Failure {
    pub code: Code,
    pub message: String,
    pub exit_code: Option<i32>,
    pub signal: Option<i32>,
    pub log_tail: Vec<String>,
}

/// `started_by` is not who started it any more, and this says since when and why.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct OwnerChange {
    pub from: StartedBy,
    pub at: String,
    pub reason: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PauseMethod {
    Stop,
    Native,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReleaseResult {
    Confirmed,
    ProcessGone,
    NotConfirmed,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Release {
    pub result: ReleaseResult,
    pub measured_at: String,
    pub gpu_used_before_bytes: Option<u64>,
    pub gpu_used_after_bytes: Option<u64>,
    pub process_gpu_bytes: Option<u64>,
    pub process_rss_bytes: Option<u64>,
    pub process_footprint_bytes: Option<u64>,
    pub ram_available_before_bytes: Option<u64>,
    pub ram_available_after_bytes: Option<u64>,
    pub released_bytes: Option<u64>,
    pub message: String,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Pause {
    pub since: String,
    pub method: PauseMethod,
    pub port: Option<u16>,
    pub release: Option<Release>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Instance {
    pub instance_id: String,
    pub name: String,
    pub origin: String,
    pub started_by: StartedBy,
    pub owner_change: Option<OwnerChange>,
    pub state: State,
    pub state_since: String,
    pub profile: Option<String>,
    pub pid: Option<u32>,
    pub port: Option<u16>,
    pub started_at: Option<String>,
    pub url_here: Option<String>,
    pub runner_version: Option<String>,
    pub binary: Option<String>,
    /// Empty when Dojo did not install the binary.
    pub binary_checks: Vec<Check>,
    pub restart_needed: Vec<String>,
    pub warnings: Vec<String>,
    pub resident_model: Option<String>,
    pub context: Option<u64>,
    pub slots: Option<u64>,
    pub active_requests: Option<u64>,
    pub failure: Option<Failure>,
    pub operation_id: Option<String>,
    #[serde(default)]
    pub pause: Option<Pause>,
    /// What it serves of the local override, when it was started for Primary while one was there: the file, the
    /// arguments as they may be shown, and the names of the variables. `profile` stays the role's.
    #[serde(default, rename = "override", skip_serializing_if = "Option::is_none")]
    pub local_override: Option<Value>,
    /// The panes that the app says are in a turn on it: what a stop after the turns, a pause or a role switch waits for.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub busy_panes: Vec<String>,
    /// All panes bound to this instance, including idle sessions that will need a reconnect.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub bound_panes: Vec<String>,
    /// Since when no role uses it, after a role change moved off its profile. The app started it, so it stops when no
    /// pane of any window has used it for a while either. Absent for every other instance.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub displaced_since: Option<String>,
    /// What it was started with, as far as it may be shown: from the profile as it was launched, or from the
    /// local override's shown arguments (`source`). Absent while it has not been launched.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub asked: Option<Value>,
    /// What the load runs with, as Runner says, for this process and this load (`load_generation`). Absent until
    /// Runner has answered, and while nothing is loaded.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effective: Option<Value>,
    /// What is not as asked: `field`, `asked`, `effective`, `reason`, `severity`. Only what both sides know.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub differences: Vec<Value>,
    /// The model file: its path and size as they were at the launch, and its digest as Runner knows it. Nothing is
    /// verified here (`check` is `none`).
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub artifact: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Endpoint {
    pub endpoint_id: String,
    pub name: String,
    pub url: String,
    pub origin: String,
    pub reachable: bool,
    pub server: Option<String>,
    pub runner_version: Option<String>,
    pub resident_model: Option<String>,
    pub context: Option<u64>,
    pub slots: Option<u64>,
    pub checked_at: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Kind {
    Start,
    Stop,
    Restart,
    Pause,
    Resume,
    /// Of a Runner version. The target is the version.
    Install,
    /// Of a model into Runner's cache, by `runner --pull`. The target is `REPO:TAG`.
    Pull,
    /// Of a role to another profile when both do not fit at once: the old server stops after its turns, the new one
    /// starts, and only then is the role changed. The target is the role.
    Switch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Phase {
    Queued,
    Fetching,
    Waiting,
    Draining,
    Stopping,
    Measuring,
    Loading,
    Done,
    Failed,
    Cancelled,
}

impl Phase {
    pub fn over(self) -> bool {
        matches!(self, Phase::Done | Phase::Failed | Phase::Cancelled)
    }
}

/// What was compared when Dojo installed a Runner binary.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum Check {
    /// Its digest is the one in the release's own `SHA256SUMS`. That shows a damaged download.
    ReleaseSums,
    /// Its digest is the one built into this program. That shows a release that was replaced as well.
    BuiltInDigest,
}

/// How a process ended that was asked to.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EndedBy {
    /// It was not running.
    AlreadyStopped,
    /// By itself, after SIGTERM.
    Itself,
    /// By Runner's own limit of 10 seconds (exit code 143).
    RunnerLimit,
    /// By SIGKILL from the supervisor.
    Sigkill,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Progress {
    pub done_bytes: u64,
    pub total_bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct Operation {
    pub operation_id: String,
    pub kind: Kind,
    pub target: String,
    pub phase: Phase,
    pub started_at: String,
    pub progress: Option<Progress>,
    pub error: Option<ApiError>,
    /// Added to the design: it asks for this to be recorded and names no place for it.
    pub ended_by: Option<EndedBy>,
    #[serde(default)]
    pub waiting_for: Vec<String>,
    /// What a pull that is done fetched, and how it was checked: `check` is `sha256` when every
    /// part agreed with the Hub's digest, and `size_only` when one has no digest at the Hub, so that nothing
    /// tells its bytes from others of the same size. Only pulls have it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct SupervisorInfo {
    pub version: String,
    pub pid: u32,
    pub started_at: String,
    pub protocol: u32,
    /// `home_on_network`: its records are on a network file system. Nothing there keeps a supervisor on another
    /// machine from using them at the same time.
    #[serde(default)]
    pub warnings: Vec<String>,
}

/// RFC 3339 in UTC, to the millisecond.
pub fn rfc3339(t: SystemTime) -> String {
    let d = t.duration_since(UNIX_EPOCH).unwrap_or_default();
    let (secs, ms) = (d.as_secs(), d.subsec_millis());
    let (days, rest) = ((secs / 86_400) as i64, secs % 86_400);
    // Days to a calendar date, with years that begin in March so that a leap day is the last one.
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}.{ms:03}Z", rest / 3600, rest % 3600 / 60, rest % 60)
}

pub fn now() -> String {
    rfc3339(SystemTime::now())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn times_are_rfc_3339_in_utc() {
        let at = |s| rfc3339(UNIX_EPOCH + Duration::from_millis(s));
        assert_eq!(at(0), "1970-01-01T00:00:00.000Z");
        assert_eq!(at(951_782_399_999), "2000-02-28T23:59:59.999Z");
        assert_eq!(at(951_782_400_000), "2000-02-29T00:00:00.000Z");
        assert_eq!(at(4_107_542_400_000), "2100-03-01T00:00:00.000Z");
        assert_eq!(at(1_797_371_429_000), "2026-12-15T21:50:29.000Z");
    }

    #[test]
    fn an_answer_has_one_envelope() {
        let ok = answer(Some("7"), &Ok(json!({})));
        assert_eq!(ok.to_string(), r#"{"id":"7","ok":true,"result":{},"schema":"dojo.runner.v1"}"#);
        let e = ApiError::new(Code::PortInUse, "taken").retryable().with("port", 18200);
        let bad = answer(None, &Err(e));
        assert_eq!(bad["id"], Value::Null);
        assert_eq!(bad["error"], json!({"code":"port_in_use","message":"taken","retryable":true,"details":{"port":18200}}));
    }
}
