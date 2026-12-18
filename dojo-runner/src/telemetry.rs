//! Local Runner telemetry, live memory and estimated fit bars, condition diagnosis, and machine health.
//!
//! All measurements carry their timestamp, source, and state (`measured`, `estimated`, `stale`, or
//! `unavailable`). Missing or unsupported figures are never synthesized as zero.
use crate::contract::{Release, State};
use crate::probe::LiveSlot;
use crate::process;
use crate::roles::Role;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::BTreeMap;
use std::process::Command;
use std::sync::Arc;
use std::time::{Duration, Instant};

const ONE_GIB: u64 = 1024 * 1024 * 1024;
const VRAM_LOW_FREE_BYTES: u64 = 256 * 1024 * 1024;
const REBUILD_PREFIX_LEFT_TOKENS: u64 = 2048;
const SLOW_DECODE_MIN_TOKENS: u64 = 32;
const SLOW_DECODE_WINDOW: usize = 10;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MeasurementState {
    Measured,
    Estimated,
    Stale,
    Unavailable,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Measurement<T> {
    pub value: Option<T>,
    pub unit: String,
    pub at: Option<String>,
    pub source: String,
    pub state: MeasurementState,
    pub reason: Option<String>,
}

impl<T> Measurement<T> {
    pub fn measured(value: T, unit: &str, at: impl Into<String>, source: &str) -> Self {
        Self {
            value: Some(value),
            unit: unit.into(),
            at: Some(at.into()),
            source: source.into(),
            state: MeasurementState::Measured,
            reason: None,
        }
    }

    pub fn estimated(value: T, unit: &str, at: impl Into<String>, source: &str) -> Self {
        Self {
            value: Some(value),
            unit: unit.into(),
            at: Some(at.into()),
            source: source.into(),
            state: MeasurementState::Estimated,
            reason: None,
        }
    }

    pub fn unavailable(unit: &str, source: &str, reason: impl Into<String>) -> Self {
        Self {
            value: None,
            unit: unit.into(),
            at: None,
            source: source.into(),
            state: MeasurementState::Unavailable,
            reason: Some(reason.into()),
        }
    }

    pub fn into_stale(mut self) -> Self {
        if self.state == MeasurementState::Measured {
            self.state = MeasurementState::Stale;
        }
        self
    }

    pub fn with_state(mut self, stale: bool) -> Self {
        if stale && self.state == MeasurementState::Measured {
            self.state = MeasurementState::Stale;
        }
        self
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConditionView {
    pub code: String,
    pub message: String,
    pub since: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SlotsView {
    pub total: Measurement<u64>,
    pub busy: Measurement<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct OpenRequestView {
    pub request_id: String,
    pub pane_name: String,
    pub role: Role,
    pub sent_at: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActivityPaneView {
    pub pane_name: String,
    pub role: Role,
    pub open_since: String,
    pub request_id: String,
    pub slot: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ActivityView {
    pub slots_total: Option<u64>,
    pub slots_busy: Option<u64>,
    pub unclaimed_slots: Option<u64>,
    pub panes: Vec<ActivityPaneView>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemoryKind {
    Discrete,
    Unified,
    CpuOnly,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MemorySpace {
    Vram,
    HostRam,
    Unified,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveMemoryBar {
    pub memory: MemorySpace,
    pub device: Option<String>,
    pub mode: String,
    pub total: Measurement<u64>,
    pub this_runner: Measurement<u64>,
    pub other: Measurement<u64>,
    pub free: Measurement<u64>,
    pub budget_bytes: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ModelFileView {
    pub size_bytes: u64,
    pub in_memory: Measurement<u64>,
    pub storage: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReleaseCause {
    IdleUnload,
    #[serde(rename = "yield")]
    Yield,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MemoryReleaseView {
    pub cause: ReleaseCause,
    #[serde(flatten)]
    pub release: Release,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MemoryView {
    pub kind: MemoryKind,
    pub bars: Vec<LiveMemoryBar>,
    pub model_file: Option<ModelFileView>,
    pub release: Option<MemoryReleaseView>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EstimatedBarPart {
    pub code: String,
    pub bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct EstimatedMemoryBar {
    pub memory: MemorySpace,
    pub device: Option<String>,
    pub mode: String,
    pub total: Measurement<u64>,
    pub parts: Vec<EstimatedBarPart>,
    pub free: Measurement<u64>,
    pub budget_bytes: Option<u64>,
    pub short_bytes: Option<u64>,
    pub short_message: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct GpuHealthView {
    pub index: u32,
    pub name: Option<String>,
    pub vram_total_bytes: Measurement<u64>,
    pub vram_used_bytes: Measurement<u64>,
    pub utilization_pct: Measurement<f64>,
    pub memory_activity_pct: Measurement<f64>,
    pub power_w: Measurement<f64>,
    pub power_limit_w: Measurement<f64>,
    pub temperature_c: Measurement<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MachineView {
    pub gpus: Vec<GpuHealthView>,
    pub ram_total_bytes: Measurement<u64>,
    pub ram_available_bytes: Measurement<u64>,
    pub load_1m: Measurement<f64>,
    pub cores: Measurement<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TelemetryView {
    pub instance_id: Option<String>,
    pub endpoint_id: Option<String>,
    pub name: String,
    pub at: Option<String>,
    pub condition: ConditionView,
    pub slots: SlotsView,
    pub live: Vec<LiveSlot>,
    pub open_requests: Vec<OpenRequestView>,
    pub activity: ActivityView,
    pub memory: MemoryView,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TelemetryResponse {
    pub telemetry: Vec<TelemetryView>,
    pub machine: MachineView,
}

pub fn comma_u64(n: u64) -> String {
    let s = n.to_string();
    let mut out = String::with_capacity(s.len() + s.len() / 3);
    for (idx, ch) in s.chars().enumerate() {
        if idx > 0 && (s.len() - idx).is_multiple_of(3) {
            out.push(',');
        }
        out.push(ch);
    }
    out
}

pub fn format_gb_1024(bytes: u64) -> String {
    format!("{:.1} GB", bytes as f64 / ONE_GIB as f64)
}

#[derive(Debug, Clone, PartialEq)]
pub enum FieldReading<T> {
    Measured(T),
    Estimated(T),
    Unavailable(String),
}

impl<T: Clone> FieldReading<T> {
    pub fn into_measurement(self, unit: &str, at: &str, source: &str) -> Measurement<T> {
        match self {
            FieldReading::Measured(v) => Measurement::measured(v, unit, at, source),
            FieldReading::Estimated(v) => Measurement::estimated(v, unit, at, source),
            FieldReading::Unavailable(why) => Measurement::unavailable(unit, source, why),
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ProcRamSample {
    /// `RssAnon + RssShmem` in bytes, excluding `RssFile` mapped model pages.
    pub rss_anon_plus_shmem_bytes: u64,
    /// `RssFile` in bytes for the mapped model file line.
    pub rss_file_bytes: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct GpuCardSample {
    pub index: u32,
    pub uuid: Option<String>,
    pub name: String,
    pub vram_total_bytes: FieldReading<u64>,
    pub vram_used_bytes: FieldReading<u64>,
    pub utilization_pct: Option<FieldReading<f64>>,
    pub memory_activity_pct: Option<FieldReading<f64>>,
    pub power_w: Option<FieldReading<f64>>,
    pub power_limit_w: Option<FieldReading<f64>>,
    pub temperature_c: Option<FieldReading<f64>>,
    /// `Some(map)` when per-process figures are supported on this card, `None` when not supported.
    pub per_process_bytes: Option<BTreeMap<u32, u64>>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum GpuDriverSample {
    /// Skipped during hang backoff so OS RAM and load continue updating.
    Skipped,
    Cards(Vec<GpuCardSample>),
    Unified {
        device: Option<String>,
        reason: String,
    },
    CpuOnly {
        reason: String,
    },
    Error(String),
    TimedOut,
}

#[derive(Debug, Clone, PartialEq)]
pub struct HostSample {
    pub at: String,
    pub gpu: GpuDriverSample,
    pub ram_total_bytes: FieldReading<u64>,
    pub ram_available_bytes: FieldReading<u64>,
    pub load_1m: FieldReading<f64>,
    pub cores: FieldReading<u64>,
    pub processes: BTreeMap<u32, ProcRamSample>,
}

impl HostSample {
    pub fn unavailable(reason: &str) -> Self {
        Self {
            at: crate::contract::now(),
            gpu: GpuDriverSample::CpuOnly { reason: reason.into() },
            ram_total_bytes: FieldReading::Unavailable(reason.into()),
            ram_available_bytes: FieldReading::Unavailable(reason.into()),
            load_1m: FieldReading::Unavailable(reason.into()),
            cores: FieldReading::Unavailable(reason.into()),
            processes: BTreeMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct HostQuery {
    /// True when `machine` is watched or `telemetry.get` asks directly; false when only `telemetry` is watched.
    pub full_gpu: bool,
    pub poll_gpu: bool,
    pub pids: Vec<u32>,
    pub driver_timeout: Duration,
}

/// Injectable host and GPU probe so tests supply deterministic readings without touching real hardware.
#[derive(Clone)]
pub struct HostProbe(Arc<dyn Fn(&HostQuery) -> HostSample + Send + Sync>);

impl std::fmt::Debug for HostProbe {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("HostProbe(..)")
    }
}

impl Default for HostProbe {
    fn default() -> Self {
        Self::none()
    }
}

impl HostProbe {
    pub fn none() -> Self {
        Self(Arc::new(|_| HostSample::unavailable("Host telemetry probe is disabled")))
    }

    pub fn from_fn(f: impl Fn(&HostQuery) -> HostSample + Send + Sync + 'static) -> Self {
        Self(Arc::new(f))
    }

    pub fn real() -> Self {
        Self::from_fn(read_real_host)
    }

    pub fn read(&self, query: &HostQuery) -> HostSample {
        (self.0)(query)
    }
}

pub fn parse_proc_meminfo(text: &str) -> (FieldReading<u64>, FieldReading<u64>) {
    let mut total = None;
    let mut avail = None;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("MemTotal:") {
            total = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok()).map(|kb| kb.saturating_mul(1024));
        } else if let Some(rest) = line.strip_prefix("MemAvailable:") {
            avail = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok()).map(|kb| kb.saturating_mul(1024));
        }
    }
    let total_r = total.map_or_else(|| FieldReading::Unavailable("MemTotal is missing".into()), FieldReading::Measured);
    let avail_r = avail.map_or_else(|| FieldReading::Unavailable("MemAvailable is missing".into()), FieldReading::Measured);
    (total_r, avail_r)
}

pub fn parse_proc_status(text: &str) -> Option<ProcRamSample> {
    let mut anon = None;
    let mut shmem = 0u64;
    let mut file = 0u64;
    let mut saw_rss = false;
    for line in text.lines() {
        if let Some(rest) = line.strip_prefix("RssAnon:") {
            anon = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok());
            saw_rss = true;
        } else if let Some(rest) = line.strip_prefix("RssShmem:") {
            shmem = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok()).unwrap_or(0);
            saw_rss = true;
        } else if let Some(rest) = line.strip_prefix("RssFile:") {
            file = rest.split_whitespace().next().and_then(|w| w.parse::<u64>().ok()).unwrap_or(0);
            saw_rss = true;
        }
    }
    if !saw_rss {
        return None;
    }
    let anon_kb = anon?;
    Some(ProcRamSample {
        rss_anon_plus_shmem_bytes: anon_kb.saturating_add(shmem).saturating_mul(1024),
        rss_file_bytes: file.saturating_mul(1024),
    })
}

pub fn parse_proc_loadavg(text: &str) -> FieldReading<f64> {
    text.split_whitespace()
        .next()
        .and_then(|w| w.parse::<f64>().ok())
        .filter(|v| v.is_finite())
        .map_or_else(|| FieldReading::Unavailable("CPU load could not be read".into()), FieldReading::Measured)
}

fn parse_smi_mib(cell: &str) -> FieldReading<u64> {
    let t = cell.trim();
    if t.is_empty() || t.starts_with('[') || t.eq_ignore_ascii_case("n/a") {
        let reason = if t.is_empty() { "Not available".to_string() } else { t.to_string() };
        return FieldReading::Unavailable(reason);
    }
    match t.parse::<f64>() {
        Ok(mib) if mib.is_finite() && mib >= 0.0 => FieldReading::Measured((mib * 1048576.0).round() as u64),
        _ => FieldReading::Unavailable(t.to_string()),
    }
}

fn parse_smi_f64(cell: &str) -> FieldReading<f64> {
    let t = cell.trim();
    if t.is_empty() || t.starts_with('[') || t.eq_ignore_ascii_case("n/a") {
        let reason = if t.is_empty() { "Not available".to_string() } else { t.to_string() };
        return FieldReading::Unavailable(reason);
    }
    match t.parse::<f64>() {
        Ok(v) if v.is_finite() => FieldReading::Measured(v),
        _ => FieldReading::Unavailable(t.to_string()),
    }
}

/// Parse `nvidia-smi` GPU and compute-apps CSV outputs into structured card samples.
///
/// Expected `gpu_csv` columns:
/// - `full_gpu == false`: `index, uuid, name, memory.total, memory.used` (5 columns)
/// - `full_gpu == true`: `index, uuid, name, memory.total, memory.used, utilization.gpu, utilization.memory, power.draw, power.limit, temperature.gpu` (10 columns)
///
/// Expected `apps_csv` columns (when `Some`): `gpu_uuid, pid, used_gpu_memory`.
pub fn parse_nvidia_smi_output(gpu_csv: &str, apps_csv: Option<&str>, full_gpu: bool) -> Result<Vec<GpuCardSample>, String> {
    let mut cards = Vec::new();
    for line in gpu_csv.lines().map(str::trim).filter(|l| !l.is_empty()) {
        let cols: Vec<&str> = line.split(',').map(str::trim).collect();
        let min_cols = if full_gpu { 10 } else { 5 };
        if cols.len() < min_cols {
            return Err(line.to_string());
        }
        let index = cols[0].parse::<u32>().map_err(|_| line.to_string())?;
        let uuid = (!cols[1].is_empty() && !cols[1].starts_with('[')).then(|| cols[1].to_string());
        let name = cols[2].to_string();
        let vram_total_bytes = parse_smi_mib(cols[3]);
        let vram_used_bytes = parse_smi_mib(cols[4]);
        let (utilization_pct, memory_activity_pct, power_w, power_limit_w, temperature_c) = if full_gpu {
            (
                Some(parse_smi_f64(cols[5])),
                Some(parse_smi_f64(cols[6])),
                Some(parse_smi_f64(cols[7])),
                Some(parse_smi_f64(cols[8])),
                Some(parse_smi_f64(cols[9])),
            )
        } else {
            (None, None, None, None, None)
        };
        cards.push(GpuCardSample {
            index,
            uuid,
            name,
            vram_total_bytes,
            vram_used_bytes,
            utilization_pct,
            memory_activity_pct,
            power_w,
            power_limit_w,
            temperature_c,
            per_process_bytes: None,
        });
    }
    if cards.is_empty() {
        return Err("nvidia-smi returned no GPU rows".into());
    }

    if let Some(apps) = apps_csv {
        let mut by_uuid: BTreeMap<String, Option<BTreeMap<u32, u64>>> = BTreeMap::new();
        for c in &cards {
            if let Some(u) = &c.uuid {
                by_uuid.insert(u.clone(), Some(BTreeMap::new()));
            }
        }
        let mut any_unsupported = false;
        let mut global_procs: BTreeMap<u32, u64> = BTreeMap::new();
        for line in apps.lines().map(str::trim).filter(|l| !l.is_empty()) {
            let cols: Vec<&str> = line.split(',').map(str::trim).collect();
            if cols.len() < 3 {
                any_unsupported = true;
                break;
            }
            let Ok(pid) = cols[1].parse::<u32>() else {
                any_unsupported = true;
                break;
            };
            match parse_smi_mib(cols[2]) {
                FieldReading::Measured(bytes) => {
                    if let Some(slot) = by_uuid.get_mut(cols[0]) {
                        if let Some(map) = slot {
                            *map.entry(pid).or_insert(0) += bytes;
                        }
                    } else if cards.len() == 1 {
                        *global_procs.entry(pid).or_insert(0) += bytes;
                    }
                }
                FieldReading::Unavailable(_) | FieldReading::Estimated(_) => {
                    if let Some(slot) = by_uuid.get_mut(cols[0]) {
                        *slot = None;
                    } else {
                        any_unsupported = true;
                    }
                }
            }
        }
        if !any_unsupported {
            let single = cards.len() == 1;
            for c in &mut cards {
                if let Some(u) = &c.uuid {
                    c.per_process_bytes = by_uuid.remove(u).flatten();
                } else if single {
                    c.per_process_bytes = Some(global_procs.clone());
                }
            }
        }
    }
    Ok(cards)
}

#[cfg(any(test, target_os = "macos"))]
fn mac_readings(system: &str, vm: &str) -> (FieldReading<u64>, FieldReading<u64>, FieldReading<f64>) {
    let get = |name| system.lines().find_map(|line| line.strip_prefix(name).map(str::trim));
    let total = get("hw.memsize:").and_then(|n| n.parse().ok()).filter(|&n| n > 0);
    let load = get("vm.loadavg:")
        .and_then(|v| v.strip_prefix('{')?.strip_suffix('}')?.split_whitespace().next()?.parse::<f64>().ok())
        .filter(|v| v.is_finite() && *v >= 0.);
    // Free pages already include speculative pages. Inactive pages are potentially
    // reclaimable. Never treat that estimate as a guarantee a model will load.
    let available = (|| {
        let size = vm.lines().next()?.split_once("page size of ")?.1.split_whitespace().next()?.parse::<u64>().ok()?;
        if !size.is_power_of_two() {
            return None;
        }
        let pages = |key| vm.lines().find_map(|l| l.strip_prefix(key)?.trim().trim_end_matches('.').parse::<u64>().ok());
        pages("Pages free:")?.checked_add(pages("Pages inactive:")?)?.checked_mul(size)
    })();
    (
        total.map(FieldReading::Measured).unwrap_or_else(|| FieldReading::Unavailable("Missing memory size".into())),
        available
            .filter(|n| total.is_some_and(|t| *n <= t))
            .map(FieldReading::Estimated)
            .unwrap_or_else(|| FieldReading::Unavailable("No usable page counts".into())),
        load.map(FieldReading::Measured).unwrap_or_else(|| FieldReading::Unavailable("Missing load average".into())),
    )
}

#[cfg(target_os = "macos")]
fn mac_output(path: &str, args: &[&str], timeout: Duration) -> String {
    let mut c = Command::new(path);
    c.args(args).env_clear().env("LC_ALL", "C");
    process::output_within(c, timeout)
        .ok()
        .filter(|(e, _)| e.code == Some(0))
        .and_then(|(_, data)| String::from_utf8(data).ok())
        .unwrap_or_default()
}

fn read_real_host(query: &HostQuery) -> HostSample {
    let at = crate::contract::now();
    #[cfg(not(target_os = "macos"))]
    #[allow(unused_mut)]
    let (mut ram_total_bytes, mut ram_available_bytes) =
        (FieldReading::Unavailable("OS memory is not available".into()), FieldReading::Unavailable("OS memory is not available".into()));
    #[cfg(not(target_os = "macos"))]
    #[allow(unused_mut)]
    let mut load_1m = FieldReading::Unavailable("CPU load is not available".into());
    let cores = std::thread::available_parallelism()
        .map(|n| FieldReading::Measured(n.get() as u64))
        .unwrap_or_else(|_| FieldReading::Unavailable("Core count is not available".into()));
    #[allow(unused_mut)]
    let mut processes = BTreeMap::new();

    #[cfg(target_os = "linux")]
    {
        if let Ok(meminfo) = std::fs::read_to_string("/proc/meminfo") {
            (ram_total_bytes, ram_available_bytes) = parse_proc_meminfo(&meminfo);
        }
        if let Ok(lavg) = std::fs::read_to_string("/proc/loadavg") {
            load_1m = parse_proc_loadavg(&lavg);
        }
        for &pid in &query.pids {
            if let Ok(st) = std::fs::read_to_string(format!("/proc/{pid}/status"))
                && let Some(sample) = parse_proc_status(&st)
            {
                processes.insert(pid, sample);
            }
        }
    }

    #[cfg(target_os = "macos")]
    let (ram_total_bytes, ram_available_bytes, load_1m) = mac_readings(
        &mac_output("/usr/sbin/sysctl", &["hw.memsize", "vm.loadavg"], query.driver_timeout),
        &mac_output("/usr/bin/vm_stat", &[], query.driver_timeout),
    );
    let gpu = if !query.poll_gpu {
        GpuDriverSample::Skipped
    } else if cfg!(target_os = "macos") {
        GpuDriverSample::Unified { device: None, reason: "Not available in this release".into() }
    } else {
        let smi = std::path::Path::new("/usr/bin/nvidia-smi");
        if !smi.is_file() {
            GpuDriverSample::CpuOnly { reason: "nvidia-smi was not found".into() }
        } else {
            let gpu_flag = if query.full_gpu {
                "--query-gpu=index,uuid,name,memory.total,memory.used,utilization.gpu,utilization.memory,power.draw,power.limit,temperature.gpu"
            } else {
                "--query-gpu=index,uuid,name,memory.total,memory.used"
            };
            let run_smi = |flag: &str| -> Result<(process::Ended, Vec<u8>), String> {
                let mut c = Command::new(smi);
                c.args([flag, "--format=csv,noheader,nounits"]).env_clear().env("PATH", "/usr/bin:/bin");
                process::output_within(c, query.driver_timeout)
            };
            match run_smi(gpu_flag) {
                Err(e) if e.contains("did not end within") => GpuDriverSample::TimedOut,
                Err(e) => GpuDriverSample::Error(e),
                Ok((ended, out)) if ended.code != Some(0) => {
                    let msg = String::from_utf8_lossy(&out).trim().lines().next().unwrap_or("nvidia-smi failed").to_string();
                    let msg = if msg.is_empty() { format!("nvidia-smi ended with {ended}") } else { msg };
                    GpuDriverSample::Error(msg)
                }
                Ok((_, out)) => {
                    let gpu_csv = String::from_utf8_lossy(&out).into_owned();
                    let apps_res = run_smi("--query-compute-apps=gpu_uuid,pid,used_gpu_memory");
                    match apps_res {
                        Err(e) if e.contains("did not end within") => GpuDriverSample::TimedOut,
                        other => {
                            let apps_csv =
                                other.ok().filter(|(e, _)| e.code == Some(0)).map(|(_, b)| String::from_utf8_lossy(&b).into_owned());
                            match parse_nvidia_smi_output(&gpu_csv, apps_csv.as_deref(), query.full_gpu) {
                                Ok(cards) => GpuDriverSample::Cards(cards),
                                Err(why) => GpuDriverSample::Error(why),
                            }
                        }
                    }
                }
            }
        }
    };

    HostSample { at, gpu, ram_total_bytes, ram_available_bytes, load_1m, cores, processes }
}

/// Clamp a live RAM or unified memory bar so `this_runner + other + free == total` for any non-atomic readings.
pub fn clamp_ram_bar_parts(total: u64, available: u64, this_runner: Option<u64>) -> (Option<u64>, u64, u64) {
    match this_runner {
        Some(raw_this) => {
            let this = raw_this.min(total);
            let free = available.min(total - this);
            let other = (total - this) - free;
            (Some(this), other, free)
        }
        None => {
            let free = available.min(total);
            let other = total - free;
            (None, other, free)
        }
    }
}

/// Clamp a live VRAM bar so `this_runner + other + free == total` for any non-atomic readings.
pub fn clamp_vram_bar_parts(total: u64, used: u64, this_runner: Option<u64>) -> (Option<u64>, u64, u64) {
    let used_c = used.min(total);
    match this_runner {
        Some(raw_this) => {
            let this = raw_this.min(total);
            if used_c >= this {
                let other = used_c - this;
                let free = total - used_c;
                (Some(this), other, free)
            } else {
                // Non-atomic readings where per-process VRAM slightly exceeded card used: cut "other" at 0.
                let other = 0;
                let free = total - this;
                (Some(this), other, free)
            }
        }
        None => {
            let other = used_c;
            let free = total - used_c;
            (None, other, free)
        }
    }
}

#[derive(Debug, Clone)]
struct StoredCard {
    view: GpuHealthView,
    per_process_bytes: Option<BTreeMap<u32, u64>>,
    per_process_at: Option<String>,
}

/// Stateful host and GPU tracker handling 2s freshness, memory-only vs full polls, 3-miss staleness, and hang backoff.
#[derive(Debug, Clone)]
pub struct MachineTracker {
    memory_kind: MemoryKind,
    unified_device: Option<String>,
    cards: Vec<StoredCard>,
    gpu_unavailable_reason: String,
    gpu_missed: u32,
    gpu_backoff_until: Option<Instant>,
    last_any_at: Option<Instant>,
    last_full_at: Option<Instant>,
    ram_total_bytes: Measurement<u64>,
    ram_available_bytes: Measurement<u64>,
    load_1m: Measurement<f64>,
    cores: Measurement<u64>,
    processes: BTreeMap<u32, (String, ProcRamSample)>,
}

impl Default for MachineTracker {
    fn default() -> Self {
        let unavail = "Not yet read";
        Self {
            memory_kind: MemoryKind::CpuOnly,
            unified_device: None,
            cards: Vec::new(),
            gpu_unavailable_reason: unavail.into(),
            gpu_missed: 0,
            gpu_backoff_until: None,
            last_any_at: None,
            last_full_at: None,
            ram_total_bytes: Measurement::unavailable("bytes", "os", unavail),
            ram_available_bytes: Measurement::unavailable("bytes", "os", unavail),
            load_1m: Measurement::unavailable("load", "os", unavail),
            cores: Measurement::unavailable("cores", "os", unavail),
            processes: BTreeMap::new(),
        }
    }
}

impl MachineTracker {
    pub fn needs_full_refresh(&self, now: Instant, max_age: Duration) -> bool {
        self.last_full_at.is_none_or(|t| now.saturating_duration_since(t) >= max_age)
    }

    pub fn needs_any_refresh(&self, now: Instant, max_age: Duration) -> bool {
        self.last_any_at.is_none_or(|t| now.saturating_duration_since(t) >= max_age)
    }

    pub fn should_poll_gpu(&self, now: Instant) -> bool {
        self.gpu_backoff_until.is_none_or(|until| now >= until)
    }

    pub fn apply(&mut self, sample: HostSample, full_gpu: bool, now: Instant, missed_limit: u32, hang_backoff: Duration) {
        let at = sample.at;
        self.last_any_at = Some(now);
        if full_gpu {
            self.last_full_at = Some(now);
        }
        self.ram_total_bytes = sample.ram_total_bytes.into_measurement("bytes", &at, "os");
        self.ram_available_bytes = sample.ram_available_bytes.into_measurement("bytes", &at, "os");
        self.load_1m = sample.load_1m.into_measurement("load", &at, "os");
        self.cores = sample.cores.into_measurement("cores", &at, "os");
        for (pid, proc_ram) in sample.processes {
            self.processes.insert(pid, (at.clone(), proc_ram));
        }

        match sample.gpu {
            GpuDriverSample::Skipped => {}
            GpuDriverSample::TimedOut => {
                self.gpu_missed = self.gpu_missed.saturating_add(1);
                self.gpu_backoff_until = Some(now + hang_backoff);
                self.gpu_unavailable_reason = "GPU driver query timed out".into();
                if self.gpu_missed >= missed_limit.max(1) {
                    for c in &mut self.cards {
                        c.view.vram_total_bytes = c.view.vram_total_bytes.clone().into_stale();
                        c.view.vram_used_bytes = c.view.vram_used_bytes.clone().into_stale();
                        c.view.utilization_pct = c.view.utilization_pct.clone().into_stale();
                        c.view.memory_activity_pct = c.view.memory_activity_pct.clone().into_stale();
                        c.view.power_w = c.view.power_w.clone().into_stale();
                        c.view.power_limit_w = c.view.power_limit_w.clone().into_stale();
                        c.view.temperature_c = c.view.temperature_c.clone().into_stale();
                    }
                }
            }
            GpuDriverSample::Error(err) => {
                self.gpu_missed = 0;
                self.gpu_backoff_until = None;
                self.memory_kind = MemoryKind::Discrete;
                self.cards.clear();
                self.gpu_unavailable_reason = err;
            }
            GpuDriverSample::CpuOnly { reason } => {
                self.gpu_missed = 0;
                self.gpu_backoff_until = None;
                self.memory_kind = MemoryKind::CpuOnly;
                self.cards.clear();
                self.gpu_unavailable_reason = reason;
            }
            GpuDriverSample::Unified { device, reason } => {
                self.gpu_missed = 0;
                self.gpu_backoff_until = None;
                self.memory_kind = MemoryKind::Unified;
                self.unified_device = device;
                self.cards.clear();
                self.gpu_unavailable_reason = reason;
            }
            GpuDriverSample::Cards(raw_cards) => {
                self.gpu_missed = 0;
                self.gpu_backoff_until = None;
                self.memory_kind = MemoryKind::Discrete;
                let prev_by_idx: BTreeMap<u32, StoredCard> = self.cards.drain(..).map(|c| (c.view.index, c)).collect();
                for rc in raw_cards {
                    let prev = prev_by_idx.get(&rc.index);
                    let keep_or_unavail = |opt: Option<FieldReading<f64>>, unit: &str, prev_m: Option<&Measurement<f64>>| match opt {
                        Some(fr) => fr.into_measurement(unit, &at, "driver"),
                        None => prev_m
                            .cloned()
                            .unwrap_or_else(|| Measurement::unavailable(unit, "driver", "Detailed GPU telemetry is not watched")),
                    };
                    let view = GpuHealthView {
                        index: rc.index,
                        name: Some(rc.name),
                        vram_total_bytes: rc.vram_total_bytes.into_measurement("bytes", &at, "driver"),
                        vram_used_bytes: rc.vram_used_bytes.into_measurement("bytes", &at, "driver"),
                        utilization_pct: keep_or_unavail(rc.utilization_pct, "percent", prev.map(|p| &p.view.utilization_pct)),
                        memory_activity_pct: keep_or_unavail(rc.memory_activity_pct, "percent", prev.map(|p| &p.view.memory_activity_pct)),
                        power_w: keep_or_unavail(rc.power_w, "watts", prev.map(|p| &p.view.power_w)),
                        power_limit_w: keep_or_unavail(rc.power_limit_w, "watts", prev.map(|p| &p.view.power_limit_w)),
                        temperature_c: keep_or_unavail(rc.temperature_c, "celsius", prev.map(|p| &p.view.temperature_c)),
                    };
                    let per_process_at = rc.per_process_bytes.as_ref().map(|_| at.clone());
                    self.cards.push(StoredCard { view, per_process_bytes: rc.per_process_bytes, per_process_at });
                }
            }
        }
    }

    pub fn is_gpu_stale(&self, missed_limit: u32) -> bool {
        self.gpu_missed >= missed_limit.max(1)
    }

    pub fn ram_numbers(&self) -> (Option<u64>, Option<u64>) {
        (self.ram_total_bytes.value, self.ram_available_bytes.value)
    }

    pub fn process_gpu_bytes(&self, pid: u32) -> Option<u64> {
        let mut sum = 0u64;
        let mut any = false;
        for c in &self.cards {
            if let Some(map) = &c.per_process_bytes {
                any = true;
                sum = sum.saturating_add(map.get(&pid).copied().unwrap_or(0));
            }
        }
        any.then_some(sum)
    }

    /// Free VRAM across the cards this `pid` uses (or all readable cards when `pid` is not pinned to one).
    pub fn min_free_vram_for(&self, pid: Option<u32>) -> Option<u64> {
        if self.cards.is_empty() {
            return None;
        }
        let used_cards: Vec<&StoredCard> = pid
            .map(|p| self.cards.iter().filter(|c| c.per_process_bytes.as_ref().and_then(|m| m.get(&p)).copied().unwrap_or(0) > 0).collect())
            .unwrap_or_default();
        let iter: Box<dyn Iterator<Item = &StoredCard>> =
            if used_cards.is_empty() { Box::new(self.cards.iter()) } else { Box::new(used_cards.into_iter()) };
        iter.filter_map(|c| {
            let total = c.view.vram_total_bytes.value?;
            let used = c.view.vram_used_bytes.value?;
            Some(total.saturating_sub(used.min(total)))
        })
        .min()
    }

    /// Build `MachineView`, ordering any GPUs used by `active_pids` first, then by GPU index.
    pub fn machine_view(&self, active_pids: &[u32]) -> MachineView {
        let gpus = if self.cards.is_empty() {
            let why = &self.gpu_unavailable_reason;
            let name = if self.memory_kind == MemoryKind::Unified { self.unified_device.clone() } else { None };
            vec![GpuHealthView {
                index: 0,
                name,
                vram_total_bytes: Measurement::unavailable("bytes", "driver", why),
                vram_used_bytes: Measurement::unavailable("bytes", "driver", why),
                utilization_pct: Measurement::unavailable("percent", "driver", why),
                memory_activity_pct: Measurement::unavailable("percent", "driver", why),
                power_w: Measurement::unavailable("watts", "driver", why),
                power_limit_w: Measurement::unavailable("watts", "driver", why),
                temperature_c: Measurement::unavailable("celsius", "driver", why),
            }]
        } else {
            let mut ordered: Vec<&StoredCard> = self.cards.iter().collect();
            ordered.sort_by_key(|c| {
                let used_by_runner =
                    active_pids.iter().any(|p| c.per_process_bytes.as_ref().and_then(|m| m.get(p)).copied().unwrap_or(0) > 0);
                (!used_by_runner, c.view.index)
            });
            ordered.into_iter().map(|c| c.view.clone()).collect()
        };
        MachineView {
            gpus,
            ram_total_bytes: self.ram_total_bytes.clone(),
            ram_available_bytes: self.ram_available_bytes.clone(),
            load_1m: self.load_1m.clone(),
            cores: self.cores.clone(),
        }
    }

    /// Build `MemoryView` for one managed instance or attached server.
    pub fn memory_view(&self, inp: &MemoryBuildInput<'_>, missed_limit: u32) -> MemoryView {
        let gpu_stale = self.is_gpu_stale(missed_limit);
        let mut bars = Vec::new();
        match self.memory_kind {
            MemoryKind::Unified => {
                bars.push(self.build_unified_bar(inp));
            }
            MemoryKind::Discrete => {
                if !inp.cpu_only_profile {
                    let selected = self.select_cards_for(inp.local_pid);
                    for card in selected {
                        if let Some(bar) = self.build_vram_bar(card, inp, gpu_stale) {
                            bars.push(bar);
                        }
                    }
                }
                bars.push(self.build_host_ram_bar(inp));
            }
            MemoryKind::CpuOnly => {
                bars.push(self.build_host_ram_bar(inp));
            }
        }

        let model_file = inp.model_file_size_bytes.map(|size_bytes| {
            let in_memory = match inp.local_pid {
                Some(pid) => match self.processes.get(&pid) {
                    Some((at, pr)) => Measurement::measured(pr.rss_file_bytes, "bytes", at.clone(), "os"),
                    None => Measurement::unavailable("bytes", "os", "Mapped file pages are not available"),
                },
                None => Measurement::unavailable("bytes", "os", inp.no_pid_reason),
            };
            ModelFileView { size_bytes, in_memory, storage: "mapped".into() }
        });

        MemoryView { kind: self.memory_kind, bars, model_file, release: inp.release.cloned() }
    }

    fn select_cards_for(&self, pid: Option<u32>) -> Vec<&StoredCard> {
        if self.cards.len() <= 1 {
            return self.cards.iter().collect();
        }
        if let Some(p) = pid {
            let active: Vec<&StoredCard> =
                self.cards.iter().filter(|c| c.per_process_bytes.as_ref().and_then(|m| m.get(&p)).copied().unwrap_or(0) > 0).collect();
            if !active.is_empty() {
                return active;
            }
        }
        self.cards.iter().collect()
    }

    fn build_vram_bar(&self, card: &StoredCard, inp: &MemoryBuildInput<'_>, gpu_stale: bool) -> Option<LiveMemoryBar> {
        let total_val = card.view.vram_total_bytes.value?;
        let used_val = card.view.vram_used_bytes.value?;
        let at = card.view.vram_total_bytes.at.clone().unwrap_or_default();

        let (raw_this, no_this_reason) = match (inp.local_pid, &card.per_process_bytes) {
            (None, _) => (None, inp.no_pid_reason),
            (Some(_), None) => (None, "Driver does not report per-process GPU memory"),
            (Some(pid), Some(map)) => (Some(map.get(&pid).copied().unwrap_or(0)), ""),
        };
        let (clamped_this, other_val, free_val) = clamp_vram_bar_parts(total_val, used_val, raw_this);
        let this_at = card.per_process_at.clone().unwrap_or_else(|| at.clone());
        let this_runner = match clamped_this {
            Some(v) => Measurement::measured(v, "bytes", this_at, "driver").with_state(gpu_stale),
            None => Measurement::unavailable("bytes", "driver", no_this_reason),
        };
        Some(LiveMemoryBar {
            memory: MemorySpace::Vram,
            device: card.view.name.clone(),
            mode: "live".into(),
            total: card.view.vram_total_bytes.clone().with_state(gpu_stale),
            this_runner,
            other: Measurement::measured(other_val, "bytes", at.clone(), "driver").with_state(gpu_stale),
            free: Measurement::measured(free_val, "bytes", at, "driver").with_state(gpu_stale),
            budget_bytes: inp.vram_budget_bytes,
        })
    }

    fn build_host_ram_bar(&self, inp: &MemoryBuildInput<'_>) -> LiveMemoryBar {
        match (self.ram_total_bytes.value, self.ram_available_bytes.value) {
            (Some(total_val), Some(avail_val)) => {
                let at = self.ram_total_bytes.at.clone().unwrap_or_default();
                let proc_entry = inp.local_pid.and_then(|pid| self.processes.get(&pid));
                let raw_this = proc_entry.map(|(_, pr)| pr.rss_anon_plus_shmem_bytes);
                let (clamped_this, other_val, free_val) = clamp_ram_bar_parts(total_val, avail_val, raw_this);
                let this_runner = match (clamped_this, proc_entry) {
                    (Some(v), Some((p_at, _))) => Measurement::measured(v, "bytes", p_at.clone(), "os"),
                    _ => {
                        let why = if inp.local_pid.is_none() { inp.no_pid_reason } else { "Process resident memory is not available" };
                        Measurement::unavailable("bytes", "os", why)
                    }
                };
                LiveMemoryBar {
                    memory: MemorySpace::HostRam,
                    device: None,
                    mode: "live".into(),
                    total: self.ram_total_bytes.clone(),
                    this_runner,
                    other: Measurement::measured(other_val, "bytes", at.clone(), "os"),
                    free: Measurement::measured(free_val, "bytes", at, "os"),
                    budget_bytes: inp.ram_budget_bytes,
                }
            }
            _ => {
                let why = self.ram_total_bytes.reason.as_deref().unwrap_or("OS memory is not available");
                LiveMemoryBar {
                    memory: MemorySpace::HostRam,
                    device: None,
                    mode: "live".into(),
                    total: self.ram_total_bytes.clone(),
                    this_runner: Measurement::unavailable("bytes", "os", why),
                    other: Measurement::unavailable("bytes", "os", why),
                    free: self.ram_available_bytes.clone(),
                    budget_bytes: inp.ram_budget_bytes,
                }
            }
        }
    }

    fn build_unified_bar(&self, inp: &MemoryBuildInput<'_>) -> LiveMemoryBar {
        match (self.ram_total_bytes.value, self.ram_available_bytes.value) {
            (Some(total_val), Some(avail_val)) => {
                let at = self.ram_total_bytes.at.clone().unwrap_or_default();
                let raw_this = inp.local_pid.and(inp.health_footprint_bytes);
                let (clamped_this, other_val, free_val) = clamp_ram_bar_parts(total_val, avail_val, raw_this);
                let this_runner = match (clamped_this, inp.health_at) {
                    (Some(v), Some(h_at)) => Measurement::measured(v, "bytes", h_at, "runner_health").with_state(inp.health_stale),
                    _ => {
                        let why =
                            if inp.local_pid.is_none() { inp.no_pid_reason } else { "Runner /health did not report phys_footprint_bytes" };
                        Measurement::unavailable("bytes", "runner_health", why)
                    }
                };
                let part = |value| {
                    if self.ram_available_bytes.state == MeasurementState::Estimated {
                        Measurement::estimated(value, "bytes", at.clone(), "os")
                    } else {
                        Measurement::measured(value, "bytes", at.clone(), "os")
                    }
                };
                LiveMemoryBar {
                    memory: MemorySpace::Unified,
                    device: self.unified_device.clone(),
                    mode: "live".into(),
                    total: self.ram_total_bytes.clone(),
                    this_runner,
                    other: part(other_val),
                    free: part(free_val),
                    budget_bytes: inp.ram_budget_bytes,
                }
            }
            _ => {
                let why = self.ram_total_bytes.reason.as_deref().unwrap_or("Unified memory is not available");
                LiveMemoryBar {
                    memory: MemorySpace::Unified,
                    device: self.unified_device.clone(),
                    mode: "live".into(),
                    total: self.ram_total_bytes.clone(),
                    this_runner: Measurement::unavailable("bytes", "runner_health", why),
                    other: Measurement::unavailable("bytes", "os", why),
                    free: self.ram_available_bytes.clone(),
                    budget_bytes: inp.ram_budget_bytes,
                }
            }
        }
    }
}

pub struct MemoryBuildInput<'a> {
    pub local_pid: Option<u32>,
    pub no_pid_reason: &'a str,
    pub cpu_only_profile: bool,
    pub model_file_size_bytes: Option<u64>,
    pub health_footprint_bytes: Option<u64>,
    pub health_at: Option<&'a str>,
    pub health_stale: bool,
    pub vram_budget_bytes: Option<u64>,
    pub ram_budget_bytes: Option<u64>,
    pub release: Option<&'a MemoryReleaseView>,
}

/// Summary of one finished turn for condition diagnosis (`memory_low` page faults and `slow_decode`).
#[derive(Debug, Clone, PartialEq)]
pub struct TurnDecodeSummary {
    pub load_generation: Option<u64>,
    pub decode_tokens: u64,
    pub decode_tok_s: Option<f64>,
    pub major_page_faults: bool,
}

pub struct ConditionInput<'a> {
    /// Managed instance state, or `None` for an attached server.
    pub managed_state: Option<State>,
    pub paused: bool,
    pub process_running: bool,
    pub reachable: bool,
    pub missed_polls: u32,
    pub missed_limit: u32,
    pub ram_total_bytes: Option<u64>,
    pub ram_available_bytes: Option<u64>,
    pub free_vram_bytes: Option<u64>,
    /// `(gpu_layers, total_layers)` when placement is known.
    pub placement_layers: Option<(u64, u64)>,
    pub slots_total: Option<u64>,
    pub slots_busy: Option<u64>,
    pub open_requests_count: usize,
    pub live: &'a [LiveSlot],
    pub active_requests: Option<u64>,
    pub load_generation: Option<u64>,
    /// Finished turns in newest-first order.
    pub recent_turns: &'a [TurnDecodeSummary],
}

/// Evaluate `(code, message)` for an instance or attached server following `d82.5.6.md` section 3.5 priority order.
pub fn evaluate_condition(inp: &ConditionInput<'_>) -> (String, String) {
    // 1. From the state (managed instances, or unreachable attached server).
    if let Some(state) = inp.managed_state {
        if matches!(state, State::Draining | State::Stopping) {
            return ("draining".into(), "Draining".into());
        }
        if inp.paused && !inp.process_running {
            return ("paused".into(), "Paused".into());
        }
        match state {
            State::Unloaded => return ("unloaded".into(), "Unloaded".into()),
            State::Starting | State::Loading => return ("loading".into(), "Loading".into()),
            State::Draining | State::Stopping => return ("draining".into(), "Draining".into()),
            State::Failed => return ("failed".into(), "Failed".into()),
            State::Stopped => {
                return if inp.paused { ("paused".into(), "Paused".into()) } else { ("stopped".into(), "Stopped".into()) };
            }
            State::Serving => {}
        }
    } else if !inp.reachable {
        return ("not_answering".into(), "Runner does not answer".into());
    }

    // 2. Three polls in a row missed while the process lives.
    if inp.process_running && inp.missed_polls >= inp.missed_limit.max(1) {
        return ("not_answering".into(), "Runner does not answer".into());
    }

    // Filter recent turns belonging to the current load generation.
    let same_load = |t: &&TurnDecodeSummary| match (inp.load_generation, t.load_generation) {
        (Some(cur), Some(tg)) => cur == tg,
        _ => true,
    };

    // 3. `memory_low`: low available RAM (< 1 GiB or < 5%), major page faults on the last turn in this load,
    //    or free GPU memory < 256 MiB while some layers are on the CPU.
    let ram_low = match (inp.ram_available_bytes, inp.ram_total_bytes) {
        (Some(avail), Some(total)) if total > 0 => avail < ONE_GIB || u128::from(avail) * 20 < u128::from(total),
        (Some(avail), _) => avail < ONE_GIB,
        _ => false,
    };
    let last_turn_faulted = inp.recent_turns.iter().find(same_load).is_some_and(|t| t.major_page_faults);
    if ram_low || last_turn_faulted {
        return ("memory_low".into(), "Memory is low: reading the model from disk".into());
    }
    if let (Some(free_vram), Some((gpu_layers, layers))) = (inp.free_vram_bytes, inp.placement_layers)
        && gpu_layers < layers
        && free_vram < VRAM_LOW_FREE_BYTES
    {
        return ("memory_low".into(), format!("GPU memory is full: {gpu_layers} of {layers} layers on it"));
    }

    // 4. `waiting_for_slot`: more requests are open from panes than the server works on, and all slots are busy.
    if let (Some(total), Some(busy)) = (inp.slots_total, inp.slots_busy)
        && total > 0
        && busy >= total
        && (inp.open_requests_count as u64) > busy
    {
        let waiting = (inp.open_requests_count as u64) - busy;
        let msg = if waiting == 1 { "1 turn waits for a slot".into() } else { format!("{waiting} turns wait for a slot") };
        return ("waiting_for_slot".into(), msg);
    }

    // 5. `rebuilding_prefix`: a live request is in `prefill` with more than 2048 tokens left.
    if let Some(slot) = inp
        .live
        .iter()
        .filter(|s| s.phase == "prefill" && s.prompt_tokens.saturating_sub(s.prompt_done) > REBUILD_PREFIX_LEFT_TOKENS)
        .max_by_key(|s| s.prompt_tokens.saturating_sub(s.prompt_done))
    {
        return (
            "rebuilding_prefix".into(),
            format!("Reading the prompt: {} of {} tokens", comma_u64(slot.prompt_done), comma_u64(slot.prompt_tokens)),
        );
    }

    // 6. `slow_decode`: last turn in this load decoded >= 32 tokens at under half the median of earlier turns in this load.
    let mut load_turns = inp
        .recent_turns
        .iter()
        .filter(same_load)
        .filter(|t| t.decode_tokens >= SLOW_DECODE_MIN_TOKENS)
        .filter_map(|t| t.decode_tok_s.filter(|r| r.is_finite() && *r > 0.0));
    if let Some(last_rate) = load_turns.next() {
        let mut prior: Vec<f64> = load_turns.take(SLOW_DECODE_WINDOW).collect();
        if !prior.is_empty() {
            prior.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            let mid = prior.len() / 2;
            let median = if prior.len() % 2 == 1 { prior[mid] } else { 0.5 * (prior[mid - 1] + prior[mid]) };
            if median > 0.0 && last_rate < 0.5 * median {
                return (
                    "slow_decode".into(),
                    format!("Slower than usual: {:.0} tok/s, normally {:.0}", last_rate.round(), median.round()),
                );
            }
        }
    }

    // 7. `working` vs `idle`.
    if inp.active_requests.is_some_and(|n| n > 0) || !inp.live.is_empty() {
        ("working".into(), "Working".into())
    } else {
        ("idle".into(), "Ready".into())
    }
}

/// Build `ActivityView` from `slots_total`, `slots_busy`, live `/health` slots, and open pane requests.
///
/// Per `d82.5.9.md` section 3.1, Dojo puts a pane's name on a slot row only when there is no doubt:
/// exactly one request is open across all panes and exactly one slot is busy.
pub fn build_activity(
    slots_total: Option<u64>,
    slots_busy: Option<u64>,
    live: &[LiveSlot],
    open_requests: &[OpenRequestView],
) -> ActivityView {
    let single_slot = if open_requests.len() == 1 && slots_busy == Some(1) { Some(live.first().map_or(0, |s| s.slot)) } else { None };
    let panes = open_requests
        .iter()
        .map(|r| ActivityPaneView {
            pane_name: r.pane_name.clone(),
            role: r.role,
            open_since: r.sent_at.clone(),
            request_id: r.request_id.clone(),
            slot: single_slot,
        })
        .collect();
    let unclaimed_slots = slots_busy.map(|busy| busy.saturating_sub(open_requests.len() as u64));
    ActivityView { slots_total, slots_busy, unclaimed_slots, panes }
}

/// Build estimated memory bars from a validated `xyntetik.runner.fit.v1` object (`d82.5.7.md` sections 3.4 and 4).
pub fn estimated_bars_from_fit(checked_at: &str, raw: &Value) -> Vec<EstimatedMemoryBar> {
    let mut bars = Vec::new();
    let plan = raw["verdict"]["plan"].as_str();
    let kv = raw["verdict"]["kv_format"].as_str();
    let gpu_name = raw["plans"]["device"]["placement"]["device"].as_str().or_else(|| raw["machine"]["gpu"].as_str()).map(str::to_string);

    if plan == Some("device") {
        let placement = &raw["plans"]["device"]["placement"];
        let budget = placement["budget_bytes"].as_u64();
        let per_kv = kv.and_then(|k| placement["per_kv_format"].get(k)).filter(|v| v.is_object());
        let detail_dev = raw["detail"]["device"].as_object();

        if let Some(budget_bytes) = budget {
            if let Some(pkv) = per_kv {
                if let (Some(dev_total), Some(dev_weights)) = (pkv["device_bytes"].as_u64(), pkv["device_weight_bytes"].as_u64()) {
                    let raw_headroom = placement["headroom_bytes"].as_u64().unwrap_or(0);
                    let rest = dev_total.saturating_sub(dev_weights);
                    let headroom = raw_headroom.min(rest);
                    let cache_and_buffers = rest.saturating_sub(headroom);
                    let mut parts = vec![EstimatedBarPart { code: "weights".into(), bytes: dev_weights }];
                    if cache_and_buffers > 0 {
                        parts.push(EstimatedBarPart { code: "cache_and_buffers".into(), bytes: cache_and_buffers });
                    }
                    if headroom > 0 {
                        parts.push(EstimatedBarPart { code: "headroom".into(), bytes: headroom });
                    }
                    bars.push(finish_estimated_bar(
                        MemorySpace::Vram,
                        gpu_name.clone(),
                        checked_at,
                        budget_bytes,
                        dev_total,
                        parts,
                        Some(budget_bytes),
                    ));
                }
            } else if let Some(det) = detail_dev
                && let (Some(dev_weights), Some(non_weights)) =
                    (det.get("device_weight_bytes").and_then(Value::as_u64), det.get("non_weight_bytes").and_then(Value::as_u64))
            {
                let reserve = det.get("reserve_bytes").and_then(Value::as_u64).unwrap_or(0);
                let cache_and_buffers = non_weights.saturating_sub(reserve);
                let mut parts = vec![EstimatedBarPart { code: "weights".into(), bytes: dev_weights }];
                if cache_and_buffers > 0 {
                    parts.push(EstimatedBarPart { code: "cache_and_buffers".into(), bytes: cache_and_buffers });
                }
                if reserve > 0 {
                    parts.push(EstimatedBarPart { code: "headroom".into(), bytes: reserve });
                }
                let needed = dev_weights.saturating_add(cache_and_buffers).saturating_add(reserve);
                bars.push(finish_estimated_bar(
                    MemorySpace::Vram,
                    gpu_name.clone(),
                    checked_at,
                    budget_bytes,
                    needed,
                    parts,
                    Some(budget_bytes),
                ));
            }
        }
    }

    let (req_host, avail_host) = if plan == Some("device") {
        let dev_plan = &raw["plans"]["device"];
        let req = dev_plan["required_host_bytes"]
            .as_u64()
            .or_else(|| kv.and_then(|k| dev_plan["placement"]["per_kv_format"][k]["host_bytes"].as_u64()))
            .or_else(|| raw["plans"]["host"]["required_host_bytes"].as_u64());
        let avail = dev_plan["available_host_bytes"]
            .as_u64()
            .or_else(|| raw["machine"]["available_ram_bytes"].as_u64())
            .or_else(|| raw["plans"]["host"]["available_host_bytes"].as_u64());
        (req, avail)
    } else {
        let host_plan = &raw["plans"]["host"];
        let req = host_plan["required_host_bytes"].as_u64();
        let avail = host_plan["available_host_bytes"].as_u64().or_else(|| raw["machine"]["available_ram_bytes"].as_u64());
        (req, avail)
    };

    if let (Some(req), Some(avail)) = (req_host, avail_host) {
        let backend = raw["plans"]["device"]["placement"]["backend"].as_str();
        let space = if backend == Some("metal") { MemorySpace::Unified } else { MemorySpace::HostRam };
        let device = if space == MemorySpace::Unified { gpu_name } else { None };
        let parts = vec![EstimatedBarPart { code: "host_required".into(), bytes: req }];
        bars.push(finish_estimated_bar(space, device, checked_at, avail, req, parts, None));
    }

    bars
}

fn finish_estimated_bar(
    memory: MemorySpace,
    device: Option<String>,
    checked_at: &str,
    total_bytes: u64,
    needed_bytes: u64,
    parts: Vec<EstimatedBarPart>,
    budget_bytes: Option<u64>,
) -> EstimatedMemoryBar {
    let (free_bytes, short_bytes, short_message) = if needed_bytes > total_bytes {
        let short = needed_bytes - total_bytes;
        (0, Some(short), Some(format!("{} too much", format_gb_1024(short))))
    } else {
        (total_bytes - needed_bytes, None, None)
    };
    EstimatedMemoryBar {
        memory,
        device,
        mode: "estimated".into(),
        total: Measurement::estimated(total_bytes, "bytes", checked_at, "fit"),
        parts,
        free: Measurement::estimated(free_bytes, "bytes", checked_at, "fit"),
        budget_bytes,
        short_bytes,
        short_message,
    }
}

fn describe_measurement_bytes(m: &Measurement<u64>) -> String {
    match (m.state, m.value) {
        (MeasurementState::Unavailable, _) | (_, None) => {
            format!("Not available ({})", m.reason.as_deref().unwrap_or("unavailable"))
        }
        (MeasurementState::Stale, Some(v)) => format!("{} (stale)", format_gb_1024(v)),
        (MeasurementState::Estimated, Some(v)) => format!("{} (estimated)", format_gb_1024(v)),
        (MeasurementState::Measured, Some(v)) => format_gb_1024(v),
    }
}

pub fn describe_telemetry_item(v: &Value) -> String {
    let mut out = String::new();
    let name = v["name"].as_str().unwrap_or("-");
    let cond = v["condition"]["message"].as_str().unwrap_or("-");
    let code = v["condition"]["code"].as_str().unwrap_or("-");
    let slots = match (v["slots"]["busy"]["value"].as_u64(), v["slots"]["total"]["value"].as_u64()) {
        (Some(b), Some(t)) => format!("{b} of {t} slots busy"),
        _ => format!("slots: Not available ({})", v["slots"]["total"]["reason"].as_str().unwrap_or("unavailable")),
    };
    out += &format!("{name:<16} {cond} [{code}]  {slots}\n");
    for slot in v["live"].as_array().into_iter().flatten() {
        let idx = slot["slot"].as_u64().unwrap_or(0);
        let phase = slot["phase"].as_str().unwrap_or("-");
        if phase == "prefill" {
            let done = slot["prompt_done"].as_u64().unwrap_or(0);
            let total = slot["prompt_tokens"].as_u64().unwrap_or(0);
            out += &format!("                 slot {idx}: reading prompt, {} of {} tokens\n", comma_u64(done), comma_u64(total));
        } else {
            let gen_tok = slot["generated"].as_u64().unwrap_or(0);
            out += &format!("                 slot {idx}: {phase}, {} tokens\n", comma_u64(gen_tok));
        }
    }
    for bar in v["memory"]["bars"].as_array().into_iter().flatten() {
        let label = match bar["memory"].as_str().unwrap_or("memory") {
            "vram" => "VRAM (Live)",
            "unified" => "Unified (Live)",
            _ => "Host RAM (Live)",
        };
        if let Ok(total) = serde_json::from_value::<Measurement<u64>>(bar["total"].clone())
            && let Ok(this) = serde_json::from_value::<Measurement<u64>>(bar["this_runner"].clone())
            && let Ok(free) = serde_json::from_value::<Measurement<u64>>(bar["free"].clone())
        {
            out += &format!(
                "                 {label}: this {}, free {}, total {}\n",
                describe_measurement_bytes(&this),
                describe_measurement_bytes(&free),
                describe_measurement_bytes(&total)
            );
        }
    }
    if let Some(mf) = v["memory"]["model_file"].as_object()
        && let Some(sz) = mf.get("size_bytes").and_then(Value::as_u64)
        && let Some(in_mem_v) = mf.get("in_memory")
        && let Ok(in_mem) = serde_json::from_value::<Measurement<u64>>(in_mem_v.clone())
    {
        out += &format!(
            "                 Model file: {} of {} in memory, from disk\n",
            describe_measurement_bytes(&in_mem),
            format_gb_1024(sz)
        );
    }
    if let Some(msg) = v["memory"]["release"]["message"].as_str() {
        out += &format!("                 Release: {msg}\n");
    }
    out
}

pub fn describe_machine(m: &Value) -> String {
    let mut out = String::new();
    if let Ok(ram_avail) = serde_json::from_value::<Measurement<u64>>(m["ram_available_bytes"].clone())
        && let Ok(ram_tot) = serde_json::from_value::<Measurement<u64>>(m["ram_total_bytes"].clone())
    {
        out += &format!("computer RAM: {} available of {}\n", describe_measurement_bytes(&ram_avail), describe_measurement_bytes(&ram_tot));
    }
    match (m["load_1m"]["value"].as_f64(), m["cores"]["value"].as_u64()) {
        (Some(load), Some(cores)) => out += &format!("CPU load: {load:.2} ({cores} cores)\n"),
        _ => {
            let why = m["load_1m"]["reason"].as_str().unwrap_or("unavailable");
            out += &format!("CPU load: Not available ({why})\n");
        }
    }
    for g in m["gpus"].as_array().into_iter().flatten() {
        let idx = g["index"].as_u64().unwrap_or(0);
        let name = g["name"].as_str().unwrap_or("GPU");
        let util = match g["utilization_pct"]["value"].as_f64() {
            Some(u) => {
                let stale = if g["utilization_pct"]["state"] == "stale" { " (stale)" } else { "" };
                format!("{u:.0}%{stale}")
            }
            None => format!("Not available ({})", g["utilization_pct"]["reason"].as_str().unwrap_or("unavailable")),
        };
        let temp = match g["temperature_c"]["value"].as_f64() {
            Some(t) => format!("{t:.0} C"),
            None => format!("Not available ({})", g["temperature_c"]["reason"].as_str().unwrap_or("unavailable")),
        };
        out += &format!("GPU {idx} ({name}): use {util}, temp {temp}\n");
    }
    out
}

pub fn describe_telemetry(v: &Value) -> String {
    let mut out = String::new();
    let list = v["telemetry"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    if list.is_empty() {
        out += "nothing is managed or attached\n";
    } else {
        for item in list {
            out += &describe_telemetry_item(item);
        }
    }
    if v["machine"].is_object() {
        out += &describe_machine(&v["machine"]);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn mac_sample_keeps_available_an_estimate_and_uses_the_reported_page_size() {
        let vm = "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 62217.\nPages inactive: 116591.\nPages speculative: 13597.";
        let (total, available, load) = mac_readings("hw.memsize: 8589934592\nvm.loadavg: { 1.70 1.97 2.02 }", vm);
        assert_eq!(total, FieldReading::Measured(8589934592));
        let m = available.into_measurement("bytes", "now", "os");
        assert_eq!(m.value, Some((62217 + 116591) * 16384));
        assert_eq!(m.state, MeasurementState::Estimated);
        assert_eq!(load, FieldReading::Measured(1.70));
        for broken in [vm.replace("inactive", "unknown"), vm.replace("16384", "0"), vm.replace("62217", "18446744073709551615")] {
            assert!(matches!(mac_readings("hw.memsize: 8589934592", &broken).1, FieldReading::Unavailable(_)));
        }
        let (total, _, load) = mac_readings("hw.memsize: 0\nvm.loadavg: { NaN }", "");
        assert!(matches!((total, load), (FieldReading::Unavailable(_), FieldReading::Unavailable(_))));
    }

    fn base_condition_input<'a>(live: &'a [LiveSlot], turns: &'a [TurnDecodeSummary]) -> ConditionInput<'a> {
        ConditionInput {
            managed_state: Some(State::Serving),
            paused: false,
            process_running: true,
            reachable: true,
            missed_polls: 0,
            missed_limit: 3,
            ram_total_bytes: Some(64 * ONE_GIB),
            ram_available_bytes: Some(32 * ONE_GIB),
            free_vram_bytes: Some(4 * ONE_GIB),
            placement_layers: Some((40, 40)),
            slots_total: Some(2),
            slots_busy: Some(0),
            open_requests_count: 0,
            live,
            active_requests: Some(0),
            load_generation: Some(1),
            recent_turns: turns,
        }
    }

    #[test]
    fn condition_rules_follow_exact_priority_order_and_wording() {
        let empty_live: [LiveSlot; 0] = [];
        let empty_turns: [TurnDecodeSummary; 0] = [];

        // Idle vs Working.
        let mut inp = base_condition_input(&empty_live, &empty_turns);
        assert_eq!(evaluate_condition(&inp), ("idle".into(), "Ready".into()));
        inp.active_requests = Some(1);
        assert_eq!(evaluate_condition(&inp), ("working".into(), "Working".into()));

        // `slow_decode`: last turn in this load < 0.5 * median of earlier >=32-token turns in this load.
        let turns = vec![
            TurnDecodeSummary { load_generation: Some(1), decode_tokens: 64, decode_tok_s: Some(12.0), major_page_faults: false },
            TurnDecodeSummary { load_generation: Some(1), decode_tokens: 80, decode_tok_s: Some(31.0), major_page_faults: false },
            TurnDecodeSummary { load_generation: Some(1), decode_tokens: 96, decode_tok_s: Some(30.0), major_page_faults: false },
            TurnDecodeSummary { load_generation: Some(1), decode_tokens: 48, decode_tok_s: Some(32.0), major_page_faults: false },
        ];
        let inp_slow = base_condition_input(&empty_live, &turns);
        assert_eq!(evaluate_condition(&inp_slow), ("slow_decode".into(), "Slower than usual: 12 tok/s, normally 31".into()));

        // Turns from an earlier `load_generation` or under 32 tokens do not trigger `slow_decode`.
        let short_or_old = vec![
            TurnDecodeSummary { load_generation: Some(2), decode_tokens: 16, decode_tok_s: Some(5.0), major_page_faults: false },
            TurnDecodeSummary { load_generation: Some(1), decode_tokens: 80, decode_tok_s: Some(40.0), major_page_faults: false },
        ];
        let mut inp_gen2 = base_condition_input(&empty_live, &short_or_old);
        inp_gen2.load_generation = Some(2);
        assert_eq!(evaluate_condition(&inp_gen2).0, "idle");

        // `rebuilding_prefix` outranks `slow_decode` when >2048 prefill tokens remain.
        let prefill_live = [LiveSlot { slot: 0, phase: "prefill".into(), prompt_tokens: 41_200, prompt_done: 8_200, generated: 0 }];
        let mut inp_rebuild = base_condition_input(&prefill_live, &turns);
        inp_rebuild.slots_busy = Some(1);
        inp_rebuild.active_requests = Some(1);
        assert_eq!(evaluate_condition(&inp_rebuild), ("rebuilding_prefix".into(), "Reading the prompt: 8,200 of 41,200 tokens".into()));

        // `waiting_for_slot` outranks `rebuilding_prefix`.
        let mut inp_wait = base_condition_input(&prefill_live, &turns);
        inp_wait.slots_total = Some(2);
        inp_wait.slots_busy = Some(2);
        inp_wait.open_requests_count = 3;
        assert_eq!(evaluate_condition(&inp_wait), ("waiting_for_slot".into(), "1 turn waits for a slot".into()));
        inp_wait.open_requests_count = 4;
        assert_eq!(evaluate_condition(&inp_wait), ("waiting_for_slot".into(), "2 turns wait for a slot".into()));

        // `memory_low` (partial GPU VRAM < 256 MiB, low RAM, or major page faults) outranks `waiting_for_slot`.
        let mut inp_vram_low = inp_wait;
        inp_vram_low.free_vram_bytes = Some(128 * 1024 * 1024);
        inp_vram_low.placement_layers = Some((22, 40));
        assert_eq!(evaluate_condition(&inp_vram_low), ("memory_low".into(), "GPU memory is full: 22 of 40 layers on it".into()));

        let mut inp_ram_low = base_condition_input(&prefill_live, &turns);
        inp_ram_low.ram_available_bytes = Some(512 * 1024 * 1024);
        assert_eq!(evaluate_condition(&inp_ram_low), ("memory_low".into(), "Memory is low: reading the model from disk".into()));

        let fault_turns =
            vec![TurnDecodeSummary { load_generation: Some(1), decode_tokens: 64, decode_tok_s: Some(30.0), major_page_faults: true }];
        let inp_fault = base_condition_input(&empty_live, &fault_turns);
        assert_eq!(evaluate_condition(&inp_fault), ("memory_low".into(), "Memory is low: reading the model from disk".into()));

        // `not_answering` outranks `memory_low`.
        let mut inp_silent = inp_ram_low;
        inp_silent.missed_polls = 3;
        assert_eq!(evaluate_condition(&inp_silent), ("not_answering".into(), "Runner does not answer".into()));

        // Lifecycle states outrank everything else.
        for (state, paused, running, want_code, want_msg) in [
            (State::Stopped, true, false, "paused", "Paused"),
            (State::Unloaded, false, true, "unloaded", "Unloaded"),
            (State::Starting, false, true, "loading", "Loading"),
            (State::Loading, false, true, "loading", "Loading"),
            (State::Draining, true, true, "draining", "Draining"),
            (State::Failed, false, false, "failed", "Failed"),
            (State::Stopped, false, false, "stopped", "Stopped"),
        ] {
            let mut s_inp = base_condition_input(&prefill_live, &fault_turns);
            s_inp.managed_state = Some(state);
            s_inp.paused = paused;
            s_inp.process_running = running;
            s_inp.missed_polls = 5;
            assert_eq!(evaluate_condition(&s_inp), (want_code.into(), want_msg.into()));
        }
    }

    #[test]
    fn live_bar_parts_never_exceed_total_for_adversarial_and_random_readings() {
        // Deterministic LCG sweep across wide, overflowing, and non-atomic triples.
        let mut seed: u64 = 0x9e37_79b9_7f4a_7c15;
        let mut next = || {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            seed
        };
        for _ in 0..2_000 {
            let total = next() % (128 * ONE_GIB);
            let a = next() % (256 * ONE_GIB);
            let b = next() % (256 * ONE_GIB);
            for opt_this in [Some(b), None] {
                let (t1, o1, f1) = clamp_ram_bar_parts(total, a, opt_this);
                let sum1 = t1.unwrap_or(0).checked_add(o1).and_then(|s| s.checked_add(f1)).expect("no overflow");
                assert_eq!(sum1, total, "ram bar sum exceeded total: total={total} avail={a} this={opt_this:?}");

                let (t2, o2, f2) = clamp_vram_bar_parts(total, a, opt_this);
                let sum2 = t2.unwrap_or(0).checked_add(o2).and_then(|s| s.checked_add(f2)).expect("no overflow");
                assert_eq!(sum2, total, "vram bar sum exceeded total: total={total} used={a} this={opt_this:?}");
            }
        }
    }

    #[test]
    fn mapped_model_pages_grow_model_file_line_without_growing_host_ram_this_runner() {
        let before =
            parse_proc_status("VmRSS:\t 2100000 kB\nRssAnon:\t 2000000 kB\nRssFile:\t  100000 kB\nRssShmem:\t    4096 kB\n").unwrap();
        let after =
            parse_proc_status("VmRSS:\t18100000 kB\nRssAnon:\t 2000000 kB\nRssFile:\t16100000 kB\nRssShmem:\t    4096 kB\n").unwrap();
        assert_eq!(before.rss_anon_plus_shmem_bytes, after.rss_anon_plus_shmem_bytes);
        assert!(after.rss_file_bytes > before.rss_file_bytes + 15 * ONE_GIB);

        let mut tracker = MachineTracker::default();
        let mut procs = BTreeMap::new();
        procs.insert(4242, after);
        tracker.apply(
            HostSample {
                at: "2026-12-18T12:00:00.000Z".into(),
                gpu: GpuDriverSample::CpuOnly { reason: "nvidia-smi was not found".into() },
                ram_total_bytes: FieldReading::Measured(64 * ONE_GIB),
                ram_available_bytes: FieldReading::Measured(40 * ONE_GIB),
                load_1m: FieldReading::Measured(0.5),
                cores: FieldReading::Measured(16),
                processes: procs,
            },
            false,
            Instant::now(),
            3,
            Duration::from_secs(10),
        );
        let mem = tracker.memory_view(
            &MemoryBuildInput {
                local_pid: Some(4242),
                no_pid_reason: "not running",
                cpu_only_profile: false,
                model_file_size_bytes: Some(16 * ONE_GIB),
                health_footprint_bytes: None,
                health_at: None,
                health_stale: false,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            3,
        );
        assert_eq!(mem.kind, MemoryKind::CpuOnly);
        assert_eq!(mem.bars.len(), 1);
        assert_eq!(mem.bars[0].this_runner.value, Some((2_000_000 + 4_096) * 1024));
        assert_eq!(mem.model_file.as_ref().unwrap().in_memory.value, Some(16_100_000 * 1024));
    }

    #[test]
    fn machine_and_memory_cover_discrete_unified_no_per_proc_na_multigpu_missing_error_and_hang_staleness() {
        let t0 = Instant::now();

        // 1. Recorded `nvidia-smi` with two cards (Runner pid 77 uses card 1), `[N/A]` power limit on card 0.
        let gpu_csv = "\
0, GPU-AAA, NVIDIA RTX 4060, 8192, 1024, 5, 2, 18.5, [N/A], 41
1, GPU-BBB, NVIDIA RTX 5060 Ti, 16384, 13312, 82, 64, 145.0, 180.0, 63";
        let apps_csv = "\
GPU-AAA, 999, 512
GPU-BBB, 77, 12288";
        let cards = parse_nvidia_smi_output(gpu_csv, Some(apps_csv), true).unwrap();
        assert_eq!(cards.len(), 2);
        assert_eq!(cards[0].power_limit_w, Some(FieldReading::Unavailable("[N/A]".into())));

        let mut tracker = MachineTracker::default();
        tracker.apply(
            HostSample {
                at: "2026-12-18T12:00:00.000Z".into(),
                gpu: GpuDriverSample::Cards(cards),
                ram_total_bytes: FieldReading::Measured(64 * ONE_GIB),
                ram_available_bytes: FieldReading::Measured(48 * ONE_GIB),
                load_1m: FieldReading::Measured(1.5),
                cores: FieldReading::Measured(16),
                processes: BTreeMap::from([(77, ProcRamSample { rss_anon_plus_shmem_bytes: 2 * ONE_GIB, rss_file_bytes: 12 * ONE_GIB })]),
            },
            true,
            t0,
            3,
            Duration::from_secs(10),
        );

        // Multi-GPU ordering: card 1 (used by pid 77) comes first in `machine_view`, and `memory_view` for pid 77 shows card 1's VRAM bar.
        let mv = tracker.machine_view(&[77]);
        assert_eq!((mv.gpus[0].index, mv.gpus[1].index), (1, 0));
        assert_eq!(mv.gpus[1].power_limit_w.state, MeasurementState::Unavailable);
        assert_eq!(mv.gpus[1].power_limit_w.reason.as_deref(), Some("[N/A]"));

        let mem_77 = tracker.memory_view(
            &MemoryBuildInput {
                local_pid: Some(77),
                no_pid_reason: "not running",
                cpu_only_profile: false,
                model_file_size_bytes: Some(13 * ONE_GIB),
                health_footprint_bytes: None,
                health_at: None,
                health_stale: false,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            3,
        );
        assert_eq!(mem_77.bars.len(), 2);
        assert_eq!(mem_77.bars[0].memory, MemorySpace::Vram);
        assert_eq!(mem_77.bars[0].device.as_deref(), Some("NVIDIA RTX 5060 Ti"));
        assert_eq!(mem_77.bars[0].this_runner.value, Some(12 * ONE_GIB));
        assert_eq!(mem_77.bars[0].other.value, Some(ONE_GIB));
        assert_eq!(mem_77.bars[0].free.value, Some(3 * ONE_GIB));

        // 2. Driver hangs 3 times in a row: GPU figures transition to `stale` (keeping last value and `at`),
        //    while OS RAM and CPU load keep advancing!
        for step in 1..=3 {
            let now_step = t0 + Duration::from_secs(step * 15);
            tracker.apply(
                HostSample {
                    at: format!("2026-12-18T12:00:{:02}.000Z", step * 15),
                    gpu: GpuDriverSample::TimedOut,
                    ram_total_bytes: FieldReading::Measured(64 * ONE_GIB),
                    ram_available_bytes: FieldReading::Measured((48 - step) * ONE_GIB),
                    load_1m: FieldReading::Measured(2.0 + step as f64),
                    cores: FieldReading::Measured(16),
                    processes: BTreeMap::new(),
                },
                true,
                now_step,
                3,
                Duration::from_secs(10),
            );
            let want_gpu_state = if step < 3 { MeasurementState::Measured } else { MeasurementState::Stale };
            let mv_step = tracker.machine_view(&[77]);
            assert_eq!(mv_step.gpus[0].utilization_pct.state, want_gpu_state);
            assert_eq!(mv_step.gpus[0].utilization_pct.value, Some(82.0));
            assert_eq!(mv_step.gpus[0].utilization_pct.at.as_deref(), Some("2026-12-18T12:00:00.000Z"));
            assert_eq!(mv_step.ram_available_bytes.state, MeasurementState::Measured);
            assert_eq!(mv_step.ram_available_bytes.value, Some((48 - step) * ONE_GIB));
        }

        // 3. Card without per-process figures (`apps_csv: None`), and card with `[N/A]` VRAM total/used.
        let no_proc_cards = parse_nvidia_smi_output("0, GPU-CCC, Slice Card, 8192, 2048", None, false).unwrap();
        let mut slice_tracker = MachineTracker::default();
        slice_tracker.apply(
            HostSample {
                at: "2026-12-18T12:01:00.000Z".into(),
                gpu: GpuDriverSample::Cards(no_proc_cards),
                ram_total_bytes: FieldReading::Measured(32 * ONE_GIB),
                ram_available_bytes: FieldReading::Measured(20 * ONE_GIB),
                load_1m: FieldReading::Measured(0.4),
                cores: FieldReading::Measured(8),
                processes: BTreeMap::new(),
            },
            false,
            t0,
            3,
            Duration::from_secs(10),
        );
        let slice_mem = slice_tracker.memory_view(
            &MemoryBuildInput {
                local_pid: Some(77),
                no_pid_reason: "not running",
                cpu_only_profile: false,
                model_file_size_bytes: None,
                health_footprint_bytes: None,
                health_at: None,
                health_stale: false,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            3,
        );
        assert_eq!(slice_mem.bars[0].this_runner.state, MeasurementState::Unavailable);
        assert_eq!(slice_mem.bars[0].this_runner.value, None);
        assert_eq!(slice_mem.bars[0].other.value, Some(2 * ONE_GIB));
        assert_eq!(slice_mem.bars[0].free.value, Some(6 * ONE_GIB));

        let blind_cards = parse_nvidia_smi_output("0, GPU-DDD, Blind Slice, [N/A], [N/A]", None, false).unwrap();
        slice_tracker.apply(
            HostSample {
                at: "2026-12-18T12:02:00.000Z".into(),
                gpu: GpuDriverSample::Cards(blind_cards),
                ram_total_bytes: FieldReading::Measured(32 * ONE_GIB),
                ram_available_bytes: FieldReading::Measured(20 * ONE_GIB),
                load_1m: FieldReading::Measured(0.4),
                cores: FieldReading::Measured(8),
                processes: BTreeMap::new(),
            },
            false,
            t0,
            3,
            Duration::from_secs(10),
        );
        let blind_mem = slice_tracker.memory_view(
            &MemoryBuildInput {
                local_pid: Some(77),
                no_pid_reason: "not running",
                cpu_only_profile: false,
                model_file_size_bytes: None,
                health_footprint_bytes: None,
                health_at: None,
                health_stale: false,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            3,
        );
        assert_eq!(blind_mem.kind, MemoryKind::Discrete);
        assert_eq!(blind_mem.bars.len(), 1, "unreadable VRAM must omit the VRAM bar instead of drawing 0");
        assert_eq!(blind_mem.bars[0].memory, MemorySpace::HostRam);

        // 4. Apple Silicon unified memory uses `phys_footprint_bytes` from `/health`.
        let mut unified = MachineTracker::default();
        unified.apply(
            HostSample {
                at: "2026-12-18T12:03:00.000Z".into(),
                gpu: GpuDriverSample::Unified { device: Some("Apple M4 Pro".into()), reason: "Not available in this release".into() },
                ram_total_bytes: FieldReading::Measured(24 * ONE_GIB),
                ram_available_bytes: FieldReading::Estimated(6 * ONE_GIB),
                load_1m: FieldReading::Measured(1.1),
                cores: FieldReading::Measured(12),
                processes: BTreeMap::new(),
            },
            true,
            t0,
            3,
            Duration::from_secs(10),
        );
        let unified_mem = unified.memory_view(
            &MemoryBuildInput {
                local_pid: Some(501),
                no_pid_reason: "not running",
                cpu_only_profile: false,
                model_file_size_bytes: None,
                health_footprint_bytes: Some(14 * ONE_GIB),
                health_at: Some("2026-12-18T12:03:00.000Z"),
                health_stale: false,
                vram_budget_bytes: None,
                ram_budget_bytes: None,
                release: None,
            },
            3,
        );
        assert_eq!(unified_mem.kind, MemoryKind::Unified);
        assert_eq!(unified_mem.bars.len(), 1);
        assert_eq!(unified_mem.bars[0].memory, MemorySpace::Unified);
        assert_eq!(unified_mem.bars[0].this_runner.value, Some(14 * ONE_GIB));
        assert_eq!(unified_mem.bars[0].this_runner.source, "runner_health");
        assert_eq!(unified_mem.bars[0].other.value, Some(4 * ONE_GIB));
        assert_eq!(unified_mem.bars[0].free.value, Some(6 * ONE_GIB));
        assert_eq!(unified_mem.bars[0].free.state, MeasurementState::Estimated);
        assert_eq!(unified_mem.bars[0].other.state, MeasurementState::Estimated);

        // 5. Missing `nvidia-smi` reports `"nvidia-smi was not found"` on every GPU figure in `machine`.
        let mut missing = MachineTracker::default();
        missing.apply(
            HostSample {
                at: "2026-12-18T12:04:00.000Z".into(),
                gpu: GpuDriverSample::CpuOnly { reason: "nvidia-smi was not found".into() },
                ram_total_bytes: FieldReading::Measured(16 * ONE_GIB),
                ram_available_bytes: FieldReading::Measured(10 * ONE_GIB),
                load_1m: FieldReading::Measured(0.2),
                cores: FieldReading::Measured(4),
                processes: BTreeMap::new(),
            },
            true,
            t0,
            3,
            Duration::from_secs(10),
        );
        let mv_missing = missing.machine_view(&[]);
        assert_eq!(mv_missing.gpus[0].utilization_pct.reason.as_deref(), Some("nvidia-smi was not found"));
        assert_eq!(mv_missing.gpus[0].temperature_c.reason.as_deref(), Some("nvidia-smi was not found"));
    }

    #[test]
    fn estimated_fit_bars_cover_device_fit_and_shortfall_wording() {
        let fit_ok = json!({
            "machine": {"available_ram_bytes": 32 * ONE_GIB, "gpu": "Test GPU"},
            "verdict": {"code": "fits", "plan": "device", "kv_format": "f16"},
            "plans": {
                "host": {"code": "fits", "kv_format": "f16", "required_host_bytes": 12 * ONE_GIB, "available_host_bytes": 32 * ONE_GIB},
                "device": {
                    "code": "fits",
                    "kv_format": "f16",
                    "required_host_bytes": 4 * ONE_GIB,
                    "available_host_bytes": 32 * ONE_GIB,
                    "placement": {
                        "backend": "cuda",
                        "device": "Test GPU",
                        "budget_bytes": 16 * ONE_GIB,
                        "headroom_bytes": ONE_GIB,
                        "per_kv_format": {
                            "f16": {
                                "gpu_layers": 40,
                                "layers": 40,
                                "host_bytes": 4 * ONE_GIB,
                                "device_bytes": 14 * ONE_GIB,
                                "device_weight_bytes": 10 * ONE_GIB
                            }
                        }
                    }
                }
            }
        });
        let bars = estimated_bars_from_fit("2026-12-18T12:10:00.000Z", &fit_ok);
        assert_eq!(bars.len(), 2);
        assert_eq!(bars[0].memory, MemorySpace::Vram);
        assert_eq!(bars[0].mode, "estimated");
        assert_eq!(
            bars[0].parts,
            vec![
                EstimatedBarPart { code: "weights".into(), bytes: 10 * ONE_GIB },
                EstimatedBarPart { code: "cache_and_buffers".into(), bytes: 3 * ONE_GIB },
                EstimatedBarPart { code: "headroom".into(), bytes: ONE_GIB },
            ]
        );
        assert_eq!(bars[0].free.value, Some(2 * ONE_GIB));
        assert_eq!(bars[0].short_bytes, None);

        // Host fit that exceeds available RAM by 6.1 GiB: bar is full (`free == 0`) and reports `"6.1 GB too much"`.
        let over = (6.1 * ONE_GIB as f64).round() as u64;
        let fit_over = json!({
            "machine": {"available_ram_bytes": 16 * ONE_GIB, "gpu": null},
            "verdict": {"code": "does_not_fit", "plan": "host", "kv_format": "f16"},
            "plans": {
                "host": {
                    "code": "does_not_fit",
                    "kv_format": "f16",
                    "required_host_bytes": 16 * ONE_GIB + over,
                    "available_host_bytes": 16 * ONE_GIB
                },
                "device": null
            }
        });
        let over_bars = estimated_bars_from_fit("2026-12-18T12:11:00.000Z", &fit_over);
        assert_eq!(over_bars.len(), 1);
        assert_eq!(over_bars[0].free.value, Some(0));
        assert_eq!(over_bars[0].short_bytes, Some(over));
        assert_eq!(over_bars[0].short_message.as_deref(), Some("6.1 GB too much"));
    }
}
