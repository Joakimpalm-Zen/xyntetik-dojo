//! OS, process and GPU readings.
use super::*;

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

/// One reading of this computer's memory, outside any supervisor: what `machine --json` says, for a window
/// whose supervisor is not running. The OS once and the GPU driver once, each within `driver_timeout`. It
/// starts nothing and writes nothing.
pub fn machine_once(host: &HostProbe, driver_timeout: Duration) -> MachineView {
    let query = HostQuery { full_gpu: true, poll_gpu: true, pids: Vec::new(), driver_timeout };
    let mut tracker = MachineTracker::default();
    tracker.apply(host.read(&query), query.full_gpu, Instant::now(), 1, Duration::ZERO);
    tracker.machine_view(&[])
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
        let start = cols.len() - (min_cols - 3);
        let name = cols[2..start].join(", ").trim_matches('"').to_owned();
        let metrics = &cols[start..];
        let vram_total_bytes = parse_smi_mib(metrics[0]);
        let vram_used_bytes = parse_smi_mib(metrics[1]);
        let (utilization_pct, memory_activity_pct, power_w, power_limit_w, temperature_c) = if full_gpu {
            (
                Some(parse_smi_f64(metrics[2])),
                Some(parse_smi_f64(metrics[3])),
                Some(parse_smi_f64(metrics[4])),
                Some(parse_smi_f64(metrics[5])),
                Some(parse_smi_f64(metrics[6])),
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
pub(super) fn mac_readings(total: u64, available: u64, load: f64) -> (FieldReading<u64>, FieldReading<u64>, FieldReading<f64>) {
    let total_bytes = if total > 0 { FieldReading::Measured(total) } else { FieldReading::Unavailable("Missing memory size".into()) };
    let available_bytes = if available > 0 && available <= total {
        FieldReading::Estimated(available)
    } else {
        FieldReading::Unavailable("No usable page counts".into())
    };
    let load = if load.is_finite() && load >= 0.0 {
        FieldReading::Measured(load)
    } else {
        FieldReading::Unavailable("Missing system load".into())
    };
    (total_bytes, available_bytes, load)
}

#[cfg(target_os = "macos")]
fn mac_memory() -> (FieldReading<u64>, FieldReading<u64>, FieldReading<f64>) {
    // Native Mach statistics include speculative pages in the free count. Reclaimable
    // inactive and purgeable pages remain an estimate, just as in Runner.
    let mut system = sysinfo::System::new();
    system.refresh_memory_specifics(sysinfo::MemoryRefreshKind::nothing().with_ram());
    mac_readings(system.total_memory(), system.available_memory(), sysinfo::System::load_average().one)
}

pub(super) fn nvidia_sample(smi: &std::path::Path, full_gpu: bool, timeout: Duration) -> GpuDriverSample {
    let gpu_flag = if full_gpu {
        "--query-gpu=index,uuid,name,memory.total,memory.used,utilization.gpu,utilization.memory,power.draw,power.limit,temperature.gpu"
    } else {
        "--query-gpu=index,uuid,name,memory.total,memory.used"
    };
    let run_smi = |flag: &str| {
        let mut c = Command::new(smi);
        c.args([flag, "--format=csv,noheader,nounits"]).env_clear().env("PATH", "/usr/bin:/bin");
        process::output_until_io(c, timeout, &|| false)
    };
    match run_smi(gpu_flag) {
        Err(e) if e.kind() == std::io::ErrorKind::TimedOut => GpuDriverSample::TimedOut,
        Err(e) => GpuDriverSample::Error(e.to_string()),
        Ok((ended, out)) if ended.code != Some(0) => {
            let msg = String::from_utf8_lossy(&out).trim().lines().next().unwrap_or("nvidia-smi failed").to_string();
            let msg = if msg.is_empty() { format!("nvidia-smi ended with {ended}") } else { msg };
            GpuDriverSample::Error(msg)
        }
        Ok((_, out)) => {
            let gpu_csv = String::from_utf8_lossy(&out).into_owned();
            let apps_res = run_smi("--query-compute-apps=gpu_uuid,pid,used_gpu_memory");
            match apps_res {
                Err(e) if e.kind() == std::io::ErrorKind::TimedOut => GpuDriverSample::TimedOut,
                other => {
                    let apps_csv = other.ok().filter(|(e, _)| e.code == Some(0)).map(|(_, b)| String::from_utf8_lossy(&b).into_owned());
                    match parse_nvidia_smi_output(&gpu_csv, apps_csv.as_deref(), full_gpu) {
                        Ok(cards) => GpuDriverSample::Cards(cards),
                        Err(why) => GpuDriverSample::Error(why),
                    }
                }
            }
        }
    }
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
    let (ram_total_bytes, ram_available_bytes, load_1m) = mac_memory();
    let gpu = if !query.poll_gpu {
        GpuDriverSample::Skipped
    } else if cfg!(target_os = "macos") {
        GpuDriverSample::Unified { device: None, reason: "Not available in this release".into() }
    } else {
        let smi = std::path::Path::new("/usr/bin/nvidia-smi");
        if !smi.is_file() {
            GpuDriverSample::CpuOnly { reason: "nvidia-smi was not found".into() }
        } else {
            nvidia_sample(smi, query.full_gpu, query.driver_timeout)
        }
    };

    HostSample { at, gpu, ram_total_bytes, ram_available_bytes, load_1m, cores, processes }
}
