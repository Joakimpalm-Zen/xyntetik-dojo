//! Every limit of the supervisor, in one place. None is a setting.
//! Tests make their own `Limits`, so that a grace of ten minutes does not take ten minutes to check.
use std::ops::RangeInclusive;
use std::time::Duration;

/// The oldest Runner this program works with.
pub const MIN_RUNNER: (u32, u32, u32) = (1, 25, 0);

/// Longest request or answer line on the socket.
pub const LINE_MAX: usize = 1 << 20;
/// Most of an HTTP body that is read from a server.
pub const BODY_MAX: usize = 4 << 20;
/// Longest path of a Unix socket that both systems take (macOS has 104 bytes with the final NUL).
pub const SOCKET_PATH_MAX: usize = 103;
/// Most of a release's `SHA256SUMS`, and of the program itself (36 MB for 1.25.1).
pub const SUMS_MAX: u64 = 64 << 10;
pub const ASSET_MAX: u64 = 512 << 20;
/// Most lines that `instance.logs` gives at once, and about how much text.
pub const LOG_LINES_MAX: usize = 10_000;
pub const LOG_TEXT_MAX: usize = 256 << 10;
/// Most that is read of a lock to find who has it: a process number and two paths, each as long as a path can be.
pub const HOLDER_MAX: u64 = 16 << 10;
/// Most that is read of what a supervisor said when it could not start: the end of it.
pub const SAID_MAX: u64 = 16 << 10;
/// Lines of Runner's output kept for a failure.
pub const TAIL_LINES: usize = 40;
/// Bounded in-memory telemetry capacities per instance or attached server (`d82.5.6.md` section 3.4).
pub const TURNS_KEPT: usize = 60;
pub const EVENTS_KEPT: usize = 200;
pub const OPEN_REQUESTS_CAP: usize = 64;
pub const LIST_LIMIT_DEFAULT: usize = 20;
pub const CLOSURE_FIELDS_SHOWN_MAX: usize = 20;

#[derive(Debug, Clone)]
pub struct Limits {
    pub supervisor_idle_exit: Duration,
    pub desktop_grace: Duration,
    pub health_poll_starting: Duration,
    /// Not in the design's table: it names only the poll during a start.
    pub health_poll_serving: Duration,
    /// Faster `/health` poll while a request runs or a client watches `machine`.
    pub health_poll_watching: Duration,
    /// How long one health request may take.
    pub health_timeout: Duration,
    /// Failed polls in a row before a serving instance gets the warning `not_answering`.
    pub missed_polls: u32,
    pub endpoint_poll: Duration,
    pub stop_kill_after: Duration,
    /// After SIGKILL only the system can still be busy with it: a disk or a driver that does not answer.
    pub killed_wait: Duration,
    pub drain_timeout_default: Duration,
    pub orphan_wait: Duration,
    pub log_cap: u64,
    pub log_keep: usize,
    pub ports_managed: RangeInclusive<u16>,
    /// Finished operations that `status` still lists.
    pub operations_kept: usize,
    /// How long the login shell may take to print its environment.
    pub shell_env_timeout: Duration,
    /// How long `runner --version` may take.
    pub version_timeout: Duration,
    /// How long `runner --info fit --format json` may take.
    pub fit_timeout: Duration,
    /// How long `runner cached --json` may take without and with digests.
    pub inventory_timeout: Duration,
    pub inventory_digest_timeout: Duration,
    /// How long a download may take to find the server, to connect, and between two pieces.
    pub download_stall: Duration,
    /// How much of each part a fit before a download fetches, one step after the other while Runner cannot read
    /// the model's header in what it has. After the last step it gives up.
    pub header_steps: [u64; 4],
    /// How often an operation's progress is told.
    pub progress_every: Duration,
    /// How often a log that is followed is looked at.
    pub log_poll: Duration,
    /// Readings of zero active requests in a row before a pause stops the server, and the time between them.
    pub yield_quiet_polls: u32,
    pub yield_quiet_interval: Duration,
    /// How long memory is read after a pause stops the server, and the time between two readings.
    pub release_measure_limit: Duration,
    pub release_measure_poll: Duration,
    /// Full computer and GPU poll interval while a client watches `machine`, and freshness window for `telemetry.get`.
    pub machine_poll_watching: Duration,
    /// Memory-only poll interval while a client watches `telemetry` without `machine`.
    pub telemetry_memory_poll: Duration,
    /// Timeout for a single GPU driver query, and backoff before retrying after a hang.
    pub driver_timeout: Duration,
    pub driver_hang_backoff: Duration,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            supervisor_idle_exit: Duration::from_secs(600),
            desktop_grace: Duration::from_secs(30),
            health_poll_starting: Duration::from_millis(250),
            health_poll_serving: Duration::from_secs(2),
            health_poll_watching: Duration::from_secs(1),
            health_timeout: Duration::from_secs(2),
            missed_polls: 3,
            endpoint_poll: Duration::from_secs(5),
            stop_kill_after: Duration::from_secs(12),
            killed_wait: Duration::from_secs(10),
            drain_timeout_default: Duration::from_secs(600),
            orphan_wait: Duration::from_secs(5),
            log_cap: 8 << 20,
            log_keep: 5,
            ports_managed: 18200..=18299,
            operations_kept: 50,
            shell_env_timeout: Duration::from_secs(10),
            version_timeout: Duration::from_secs(10),
            fit_timeout: Duration::from_secs(30),
            inventory_timeout: Duration::from_secs(30),
            inventory_digest_timeout: Duration::from_secs(600),
            download_stall: Duration::from_secs(30),
            header_steps: [16 << 20, 32 << 20, 64 << 20, 128 << 20],
            progress_every: Duration::from_millis(250),
            log_poll: Duration::from_millis(200),
            yield_quiet_polls: 3,
            yield_quiet_interval: Duration::from_secs(1),
            release_measure_limit: Duration::from_secs(10),
            release_measure_poll: Duration::from_millis(250),
            machine_poll_watching: Duration::from_secs(2),
            telemetry_memory_poll: Duration::from_secs(10),
            driver_timeout: Duration::from_secs(2),
            driver_hang_backoff: Duration::from_secs(10),
        }
    }
}
