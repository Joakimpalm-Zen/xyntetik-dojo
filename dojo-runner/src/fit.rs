//! Offline cache inventory (`runner cached --json`), and fit checks (`runner --info fit --format json`) of a
//! local profile or of a model on the Hub before it is fetched. Runner runs as a bounded subprocess, and
//! without the supervisor lock held.
use crate::contract::{ApiError, Code, now};
use crate::hub::{self, Hub, Missing, Stop};
use crate::limits::{BODY_MAX, Limits};
use crate::process;
use crate::profile::{PROFILE_SCHEMA, Profile, plain_name};
use crate::setup::{self, Env, Paths};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::fs::{DirBuilder, File, OpenOptions};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::atomic::{AtomicU64, Ordering::SeqCst};
use std::time::{SystemTime, UNIX_EPOCH};

pub const CACHED_SCHEMA: &str = "xyntetik.runner.cached.v1";
pub const FIT_SCHEMA: &str = "xyntetik.runner.fit.v1";

fn normalized_path(p: &Path) -> PathBuf {
    p.canonicalize().unwrap_or_else(|_| p.to_path_buf())
}

fn free_disk_bytes(cache_root: Option<&str>) -> Option<u64> {
    disk_bytes(cache_root).map(|(free, _)| free)
}

/// The free bytes and the size of the disk that holds `cache_root` (or its nearest folder that is there).
fn disk_bytes(cache_root: Option<&str>) -> Option<(u64, u64)> {
    let root = Path::new(cache_root?);
    let target = root.ancestors().find(|p| !p.as_os_str().is_empty() && p.exists())?;
    let vfs = nix::sys::statvfs::statvfs(target).ok()?;
    #[allow(clippy::unnecessary_cast)]
    let unit = vfs.fragment_size() as u64;
    #[allow(clippy::unnecessary_cast)]
    Some(((vfs.blocks_available() as u64).saturating_mul(unit), (vfs.blocks() as u64).saturating_mul(unit)))
}

fn profile_model_usage(profiles_dir: &Path, env: &Env) -> BTreeMap<PathBuf, Vec<String>> {
    let mut map: BTreeMap<PathBuf, Vec<String>> = BTreeMap::new();
    let Ok(meta) = profiles_dir.symlink_metadata() else { return map };
    if !meta.is_dir() || meta.uid() != nix::unistd::geteuid().as_raw() {
        return map;
    }
    let Ok(entries) = std::fs::read_dir(profiles_dir) else { return map };
    for entry in entries.flatten() {
        let file = entry.file_name();
        let Some(id) = file.to_str().and_then(|s| s.strip_suffix(".json")).filter(|s| plain_name(s)) else { continue };
        if let Some(p) =
            Profile::load(profiles_dir, id).ok().map(|p| cached_profile(&p, env)).filter(|p| !p.model_path().as_os_str().is_empty())
        {
            map.entry(normalized_path(p.model_path())).or_default().push(p.profile_id);
        }
    }
    for ids in map.values_mut() {
        ids.sort();
        ids.dedup();
    }
    map
}

pub(crate) fn cache_root(env: &Env) -> Option<PathBuf> {
    let get = |key: &str| env.get(OsStr::new(key)).filter(|v| !v.is_empty()).map(PathBuf::from);
    get("RUNNER_HF_CACHE").map(|p| Path::new("/").join(p)).or_else(|| get("HOME").map(|h| h.join(".cache/xyntetik-runner/hf")))
}

/// Only for local inspection. Launch still checks the pinned revision and digests before serving.
pub(crate) fn cached_profile(profile: &Profile, env: &Env) -> Profile {
    let resolve = || {
        if profile.model_path().is_file() {
            return None;
        }
        let (target, _, files) = profile.fetch_spec()?;
        let spec = crate::hub::parse_spec(&target).ok()?;
        let folder = cache_root(env)?.join(spec.repo.replace('/', "--"));
        if !folder.symlink_metadata().ok()?.is_dir() {
            return None;
        }
        for file in &files {
            let path = folder.join(file);
            if !path.symlink_metadata().ok()?.is_file() {
                return None;
            }
            for parent in path.ancestors().skip(1).take_while(|p| *p != folder) {
                if !parent.symlink_metadata().ok()?.is_dir() {
                    return None;
                }
            }
        }
        profile.served_from(&folder.join(files.first()?)).ok()
    };
    resolve().unwrap_or_else(|| profile.clone())
}

/// Ask the selected Runner for `cached --json --sizes-only` (or `cached --json` when `digests` is set).
pub fn inventory(paths: &Paths, env: &Env, limits: &Limits, digests: bool) -> Result<Value, ApiError> {
    process::cpu_runs_runner()?;
    let binary = setup::select_binary(paths, env.get(OsStr::new("PATH")).map(|p| p.as_os_str()))?;
    let runner_version = setup::check_version(&binary, None, env, limits.version_timeout)?;

    let mut cmd = Command::new(&binary);
    cmd.args(["cached", "--json"]);
    if !digests {
        cmd.arg("--sizes-only");
    }
    cmd.env_clear().envs(env).current_dir("/");
    // Runner refuses links during inventory. Resolve only the user-selected
    // root, keeping the no-follow rule for everything inside it.
    if let Some(root) = cache_root(env)
        && root.is_symlink()
        && let Ok(real) = root.canonicalize()
    {
        cmd.env("RUNNER_HF_CACHE", real);
    }
    let timeout = if digests { limits.inventory_digest_timeout } else { limits.inventory_timeout };
    let (ended, out) = process::output_within(cmd, timeout)
        .map_err(|e| ApiError::new(Code::Internal, e).with("runner_version", runner_version.as_str()))?;
    if ended.illegal_instruction() {
        return Err(ApiError::new(Code::CpuUnsupported, "Runner stopped on an instruction this processor does not have"));
    }
    if ended.signal.is_some() {
        return Err(ApiError::new(Code::Internal, format!("Runner {runner_version} cached ended with {ended}"))
            .with("runner_version", runner_version.as_str()));
    }
    let doc: Value = serde_json::from_slice(&out).map_err(|_| {
        ApiError::new(Code::Internal, format!("Runner {runner_version} wrote no readable cache inventory ({ended})"))
            .with("runner_version", runner_version.as_str())
    })?;
    if !doc.is_object() {
        return Err(ApiError::new(Code::Internal, format!("Runner {runner_version} wrote a non-object cache inventory"))
            .with("runner_version", runner_version.as_str()));
    }
    let got_schema = doc.get("schema_version").and_then(Value::as_str);
    if got_schema != Some(CACHED_SCHEMA) {
        let shown = got_schema.unwrap_or("none");
        return Err(ApiError::new(
            Code::UnsupportedSchema,
            format!("Runner {runner_version} returned cache schema {shown}, expected {CACHED_SCHEMA}"),
        )
        .with("runner_version", runner_version.as_str())
        .with("schema_version", shown));
    }

    let usage = profile_model_usage(&paths.profiles(), env);
    let mut models = Vec::new();
    for entry in doc.get("models").and_then(Value::as_array).into_iter().flatten() {
        let mut item = entry.clone();
        let mut used_by: Vec<String> = Vec::new();
        if let Some(p) = item.get("path").and_then(Value::as_str)
            && let Some(ids) = usage.get(&normalized_path(Path::new(p)))
        {
            used_by.extend(ids.iter().cloned());
        }
        for f in item.get("files").and_then(Value::as_array).into_iter().flatten() {
            if let Some(p) = f.get("path").and_then(Value::as_str)
                && let Some(ids) = usage.get(&normalized_path(Path::new(p)))
            {
                used_by.extend(ids.iter().cloned());
            }
        }
        used_by.sort();
        used_by.dedup();
        if let Some(obj) = item.as_object_mut() {
            obj.insert("used_by".into(), json!(used_by));
        }
        models.push(item);
    }

    let cache_root = doc.get("cache_root").cloned().unwrap_or(Value::Null);
    let free_bytes = free_disk_bytes(cache_root.as_str());
    let errors = doc.get("errors").and_then(Value::as_array).cloned().unwrap_or_default();
    Ok(json!({
        "checked_at": now(),
        "runner_version": runner_version,
        "cache_root": cache_root,
        "free_disk_bytes": free_bytes,
        "models": models,
        "errors": errors,
    }))
}

fn incomplete_fit(
    question: Value,
    runner_version: Option<String>,
    running: Vec<String>,
    code: &str,
    message: String,
    part: Option<u64>,
) -> Value {
    json!({
        "question": question,
        "checked_at": now(),
        "runner_version": runner_version,
        "answer": "incomplete",
        "missing": [{"code": code, "message": message, "part": part}],
        "source": "local_file",
        "header_bytes": null,
        "available_ram_bytes": null,
        "gpu": null,
        "gpu_layers": null,
        "layers": null,
        "context": null,
        "kv_format": null,
        "download_bytes": null,
        "disk_short": null,
        "running": running,
        "estimated_bars": [],
        "fit": null,
    })
}

/// Interpret a validated `xyntetik.runner.fit.v1` object into Dojo's fit answer fields without computing placement math.
pub fn interpret_fit_v1(question: Value, runner_version: String, running: Vec<String>, raw: Value) -> Value {
    if let Some(reason) = qwen_gate(&raw) {
        let mut v = incomplete_fit(question, Some(runner_version), running, "qwen4_unverified", reason.into(), None);
        v["fit"] = raw;
        return v;
    }
    let verdict_code = fit_code(&raw);
    let plan = raw["verdict"]["plan"].as_str();
    // Runner can recommend one format in the verdict and give the actual
    // selected format a different placement. Keep the original report intact.
    let formats = &raw["plans"]["device"]["placement"]["per_kv_format"];
    let kv_format = question["kv"]
        .as_str()
        .filter(|k| formats[*k].is_object())
        .or_else(|| raw["detail"]["inkling2_loop"]["cache_kv_format"].as_str())
        .or_else(|| raw["verdict"]["kv_format"].as_str());
    let model_layers = raw["model"]["layers"].as_i64();
    let per_kv = if plan == Some("device") {
        kv_format.map(|kv| &raw["plans"]["device"]["placement"]["per_kv_format"][kv]).filter(|v| v.is_object())
    } else {
        None
    };
    let gpu_layers = per_kv.and_then(|v| v["gpu_layers"].as_i64());
    let layers = model_layers.or_else(|| per_kv.and_then(|v| v["layers"].as_i64()));
    let answer = match verdict_code {
        "fits" if plan == Some("device") && gpu_layers.zip(layers).is_some_and(|(g, l)| g < l) => "partial_gpu".to_string(),
        other => other.to_string(),
    };
    let available_ram_bytes = raw["machine"]["available_ram_bytes"].as_u64();
    let gpu = fit_gpu(&raw);
    let context = raw["context"]["effective"].as_i64();
    let checked_at = now();
    let estimated_bars = crate::telemetry::estimated_bars_for_format(&checked_at, &raw, kv_format);

    json!({
        "question": question,
        "checked_at": checked_at,
        "runner_version": runner_version,
        "answer": answer,
        "missing": [],
        "source": "local_file",
        "header_bytes": null,
        "available_ram_bytes": available_ram_bytes,
        "gpu": gpu,
        "gpu_layers": gpu_layers,
        "layers": layers,
        "context": context,
        "kv_format": kv_format,
        "download_bytes": null,
        "disk_short": null,
        "running": running,
        "estimated_bars": estimated_bars,
        "fit": raw,
    })
}

/// Why there is no Runner to ask: an answer that is `incomplete`, or an error.
enum NoRunner {
    Missing(Missing, Option<String>),
    Error(ApiError),
}

/// The binary and the version that a start would use.
fn fit_runner(paths: &Paths, env: &Env, limits: &Limits, min_runner: Option<&str>) -> Result<(PathBuf, String), NoRunner> {
    let none = |e: ApiError| NoRunner::Missing(Missing::new("no_runner", e.message), None);
    process::cpu_runs_runner().map_err(none)?;
    let binary = setup::select_binary(paths, env.get(OsStr::new("PATH")).map(|p| p.as_os_str())).map_err(none)?;
    match setup::check_version(&binary, min_runner, env, limits.version_timeout) {
        Ok(v) => Ok((binary, v)),
        Err(e) if e.code == Code::BinaryTooOld => {
            let rv = e.details.get("runner_version").and_then(Value::as_str).map(str::to_owned);
            Err(NoRunner::Missing(Missing::new("runner_too_old", e.message), rv))
        }
        Err(e) if matches!(e.code, Code::NoBinary | Code::CpuUnsupported) => Err(none(e)),
        Err(e) => Err(NoRunner::Error(e)),
    }
}

/// Runner's fit object. One is the answer whatever the exit code: only a missing or unreadable
/// object is an error. A schema this program does not read is something missing.
pub(crate) fn run_fit(
    binary: &Path,
    args: Vec<std::ffi::OsString>,
    env: &Env,
    extra: &[(String, String)],
    limits: &Limits,
    runner_version: &str,
    cancel: &dyn Fn() -> bool,
) -> Result<Result<Value, Missing>, ApiError> {
    let mut cmd = Command::new(binary);
    // The same environment as the start that follows: the profile's own variables change the plan.
    cmd.args(&args).env_clear().envs(env).envs(extra.iter().map(|(k, v)| (k, v))).current_dir("/");
    // A question that is taken back ends Runner at once, not when it answers.
    let (ended, out) = process::output_until(cmd, limits.fit_timeout, cancel).map_err(|e| {
        if e == process::STOPPED {
            ApiError::new(Code::Cancelled, "the question was taken back")
        } else {
            ApiError::new(Code::Internal, e).with("runner_version", runner_version)
        }
    })?;
    if ended.illegal_instruction() {
        return Err(ApiError::new(Code::CpuUnsupported, "Runner stopped on an instruction this processor does not have"));
    }
    if ended.signal.is_some() {
        return Err(
            ApiError::new(Code::Internal, format!("Runner {runner_version} fit ended with {ended}")).with("runner_version", runner_version)
        );
    }
    let raw: Value = serde_json::from_slice(&out).map_err(|_| {
        ApiError::new(Code::Internal, format!("Runner {runner_version} wrote no readable fit JSON object ({ended})"))
            .with("runner_version", runner_version)
    })?;
    if !raw.is_object() {
        return Err(ApiError::new(Code::Internal, format!("Runner {runner_version} wrote a non-object fit report"))
            .with("runner_version", runner_version));
    }
    if raw.get("schema_version").and_then(Value::as_str) != Some(FIT_SCHEMA) {
        let shown = raw.get("schema_version").and_then(Value::as_str).unwrap_or("none");
        return Ok(Err(Missing::new(
            "unsupported_schema",
            format!("Runner {runner_version} returned fit schema {shown}, expected {FIT_SCHEMA}"),
        )));
    }
    // Runner 1.26's NemoChonk planner assumes 16 GiB of CUDA memory when
    // Metal cannot give a discrete budget. The Mac loader actually uses CPU.
    #[cfg(target_os = "macos")]
    if raw["model"]["architecture"] == "nemochonk"
        && raw["verdict"]["plan"] == "device"
        && raw["plans"]["device"]["placement"]["backend"] == "cuda"
        && raw["plans"]["device"]["placement"]["budget_bytes"] == 16_u64 << 30
    {
        let mut cpu = args;
        if let Some(position) = cpu.iter().position(|a| a == "--gpu") {
            if cpu.get(position + 1).is_none_or(|a| a == "off") {
                return Ok(Err(Missing::new("unsupported_plan", "Runner did not return a CPU plan for NemoChonk on this Mac")));
            }
            cpu[position + 1] = "off".into();
        } else {
            cpu.extend(["--gpu".into(), "off".into()]);
        }
        return run_fit(binary, cpu, env, extra, limits, runner_version, cancel);
    }
    Ok(Ok(raw))
}

/// Ask the selected Runner whether `profile` fits on this computer in its start environment.
pub fn check_profile(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    profile: &Profile,
    running: Vec<String>,
    cancel: &dyn Fn() -> bool,
) -> Result<Value, ApiError> {
    let profile = &cached_profile(profile, env);
    let question = profile.fit_question();
    let (binary, runner_version) = match fit_runner(paths, env, limits, profile.min_runner.as_deref()) {
        Ok(r) => r,
        Err(NoRunner::Missing(m, rv)) => return Ok(incomplete_fit(question, rv, running, m.code, m.message, m.part)),
        Err(NoRunner::Error(e)) => return Err(e),
    };

    match std::fs::metadata(profile.model_path()) {
        Ok(m) if m.is_file() => {}
        Ok(_) => {
            let msg = format!("no regular model file at {}", profile.model_path().display());
            return Ok(incomplete_fit(question, Some(runner_version), running, "not_found", msg, None));
        }
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
            let msg = format!("cannot read {}: {e}", profile.model_path().display());
            return Ok(incomplete_fit(question, Some(runner_version), running, "access_denied", msg, None));
        }
        Err(_) => {
            let msg = format!("no model file at {}", profile.model_path().display());
            return Ok(incomplete_fit(question, Some(runner_version), running, "not_found", msg, None));
        }
    }

    match profile_plan(&binary, &runner_version, env, limits, profile, cancel) {
        Ok((chosen, raw)) => {
            let mut question = question;
            if let Some(choice) = chosen {
                question["context_mode"] = json!("auto");
                question["context"] = json!(choice.tokens);
                if let Some(kv) = choice.kv {
                    question["kv"] = json!(kv);
                }
            }
            Ok(interpret_fit_v1(question, runner_version, running, raw))
        }
        Err(NoRunner::Missing(m, rv)) => Ok(incomplete_fit(question, rv, running, m.code, m.message, m.part)),
        Err(NoRunner::Error(e)) => Err(e),
    }
}

// ------------------------------------------------------------ at a start

/// The preset sizes an automatic context tries, largest first. None above the model's trained context, and the
/// trained context itself between them when it is below the largest: see `auto_sizes`.
pub const LADDER: [u32; 7] = [262_144, 131_072, 65_536, 32_768, 16_384, 8_192, 4_096];

/// The size a start takes when no size fits, with `may_page` said: this, or the trained context when that is
/// smaller. A model that does not fit in 4096 tokens is held back by its weights, not its cache.
pub const PAGE_FALLBACK: u32 = 16_384;

/// The sizes an automatic context asks about, largest first, for a model trained for `trained` tokens (None when
/// that is not known yet): the presets at or below it, and the trained context itself when it lies below the
/// largest preset and is none of them.
pub fn auto_sizes(trained: Option<u32>) -> Vec<u32> {
    let mut sizes: Vec<u32> = LADDER.iter().copied().filter(|s| trained.is_none_or(|t| *s <= t)).collect();
    if let Some(t) = trained.filter(|t| *t < LADDER[0] && !LADDER.contains(t)) {
        sizes.push(t);
    }
    sizes.sort_unstable_by(|a, b| b.cmp(a));
    sizes
}

/// What `profile_plan_steps` tells of each question: the context asked, Runner's answer, and for an automatic
/// context whether a start takes that size.
type Tell<'a> = dyn FnMut(Option<u32>, &Value, Option<bool>) + 'a;

/// Runner's cache formats, the one that takes most memory first: the order its fit tries them in.
const KV_ORDER: [&str; 4] = ["f16", "q8", "k8v4", "fp4"];

/// What a start chose for a context of `auto`: the largest size of `auto_sizes` that fits, and the cache format it
/// fits with when the profile leaves that to Runner. When none fits, `PAGE_FALLBACK` (or the trained context when
/// smaller), with `may_page` set. A native byte placement keeps its own cache even on fallback.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
pub struct Chosen {
    pub tokens: u32,
    pub kv: Option<String>,
    pub may_page: bool,
}

// Inkling can say "all_weights" after moving individual expert stacks to the
// host. A device fit for Auto needs the actual placement, including that spill.
fn inkling_split(raw: &Value) -> bool {
    let dev = &raw["detail"]["inkling2_loop"]["device"];
    dev["placed"] == "experts_on_host" || dev["ladder_stacks"].as_u64().unwrap_or(0) > 0 || dev["ladder_bytes"].as_u64().unwrap_or(0) > 0
}

fn qwen_gate(raw: &Value) -> Option<&str> {
    let gate = raw["gates"].as_array()?.iter().find(|g| g["code"] == "qwen4_unverified")?;
    Some(gate["message"].as_str().unwrap_or("Runner has not verified this Qwen4 configuration"))
}

fn fit_code(raw: &Value) -> &str {
    let code = raw["verdict"]["code"].as_str().unwrap_or("unknown");
    if matches!(code, "fits" | "fits_with_kv")
        && raw["verdict"]["plan"] == "device"
        && ((raw["model"]["architecture"] == "inkling2_loop" && inkling_split(raw))
            || (raw["model"]["architecture"] == "nemochonk" && raw["plans"]["device"]["placement"]["experts_on_host"] == "exps_warm_mlock"))
    {
        return "partial_gpu";
    }
    code
}

/// Some planners place tensors directly across two memory pools. There is
/// no layer count or menu of cache formats for these plans.
pub(crate) fn direct_placement(raw: &Value) -> Option<&Value> {
    let placement = &raw["plans"]["device"]["placement"];
    (raw["verdict"]["plan"] == "device" && placement["per_kv_format"].is_null() && placement["device_bytes"].is_u64()).then_some(placement)
}

/// Runner 1.26 reports a fallback discrete budget for NemoChonk on GB10,
/// where CPU and GPU allocations actually share one pool.
pub(crate) fn nemo_shared(raw: &Value) -> bool {
    let placement = &raw["plans"]["device"]["placement"];
    raw["model"]["architecture"] == "nemochonk"
        && placement["device"]
            .as_str()
            .or_else(|| raw["machine"]["gpu"].as_str())
            .is_some_and(|name| name.split_whitespace().any(|part| part.eq_ignore_ascii_case("GB10")))
}

fn unified_metal(placement: &Value) -> bool {
    placement["backend"] == "metal" && placement["memory"] == "unified"
}

/// Whether Auto takes this size. Some(None) leaves the cache to Runner.
/// Layered plans prefer full offload. A native placement has its own budget for each pool.
pub fn fits_at(raw: &Value, kv: Option<&str>) -> Option<Option<String>> {
    if qwen_gate(raw).is_some() {
        return None;
    }
    let code = raw["verdict"]["code"].as_str()?;
    if code != "fits" && code != "fits_with_kv" {
        return None;
    }
    // Runner's fit tries the formats in order and names the first that fits, whatever was asked.
    let first = raw["verdict"]["kv_format"].as_str()?;
    if raw["verdict"]["plan"] == "device" && raw["model"]["architecture"] == "inkling2_loop" {
        // Inkling places whole expert stacks, not a count of layers.
        let dev = &raw["detail"]["inkling2_loop"]["device"];
        let actual = raw["detail"]["inkling2_loop"]["cache_kv_format"].as_str();
        if kv.is_none() && code == "fits_with_kv" && actual != Some(first) && KV_ORDER.contains(&first) {
            // The caller must measure the proposed cache before accepting this size.
            return Some(Some(first.to_owned()));
        }
        if dev["placed"] != "all_weights" || inkling_split(raw) || kv.is_some_and(|want| actual != Some(want)) {
            return None;
        }
        return Some(None);
    }
    if let Some(placement) = direct_placement(raw) {
        let device = &raw["plans"]["device"];
        let host = device["available_host_bytes"].as_u64().or_else(|| raw["machine"]["available_ram_bytes"].as_u64())?;
        if code != "fits"
            || kv.is_some_and(|want| want != first)
            || device["kv_format"].as_str().is_some_and(|used| used != first)
            || if nemo_shared(raw) {
                placement["device_bytes"].as_u64()?.checked_add(device["required_host_bytes"].as_u64()?)? > host
            } else {
                placement["device_bytes"].as_u64()? > placement["budget_bytes"].as_u64()? || device["required_host_bytes"].as_u64()? > host
            }
        {
            return None;
        }
        // The format (e.g. FP8) describes the native cache. It need not
        // even be a valid --kv argument.
        return Some(None);
    }
    let at = |k: &str| KV_ORDER.iter().position(|x| *x == k);
    let (used, ask) = match kv {
        None => (first, (code == "fits_with_kv").then(|| first.to_string())),
        Some(k) if at(k)? >= at(first)? => (k, None),
        Some(_) => return None,
    };
    if raw["verdict"]["plan"] == "device" {
        let device = &raw["plans"]["device"];
        let placement = &device["placement"];
        // The Metal Qwen4 graph uses device operations inside a host graph.
        // Its fit has one memory estimate and no meaningful layer split.
        if unified_metal(placement) && placement["mode"] == "mixed" && placement["per_kv_format"].is_null() {
            return (device["required_host_bytes"].as_u64()? <= device["available_host_bytes"].as_u64()?).then_some(ask);
        }
        let layers = raw["model"]["layers"].as_i64()?;
        let on_card = placement["per_kv_format"][used]["gpu_layers"].as_i64()?;
        if on_card < layers {
            if kv.is_none() {
                let alt = placement["full_offload_kv_format"].as_str()?;
                if KV_ORDER.contains(&alt) && placement["per_kv_format"][alt]["gpu_layers"].as_i64() == Some(layers) {
                    return Some(Some(alt.to_owned()));
                }
            }
            return None;
        }
    }
    Some(ask)
}

/// Only fall back to a layer split Runner approved for this cache, with
/// enough space in each pool. A layer count alone is not a memory estimate.
fn measured_split(raw: &Value, tokens: u32, kv: Option<&str>) -> Option<Chosen> {
    let code = fit_code(raw);
    if !matches!(code, "fits" | "fits_with_kv")
        || raw["verdict"]["plan"] != "device"
        || raw["context"]["effective"].as_u64()? != u64::from(tokens)
        || !raw["refusal"].is_null()
        || raw["gates"].as_array().is_some_and(|g| !g.is_empty())
    {
        return None;
    }
    let first = raw["verdict"]["kv_format"].as_str()?;
    let format = kv.unwrap_or(first);
    let at = |k: &str| KV_ORDER.iter().position(|v| *v == k);
    if at(format)? < at(first)? {
        return None;
    }
    let device = &raw["plans"]["device"];
    let placement = &device["placement"];
    let split = &placement["per_kv_format"][format];
    let layers = raw["model"]["layers"].as_u64()?;
    let available = device["available_host_bytes"].as_u64().or_else(|| raw["machine"]["available_ram_bytes"].as_u64())?;
    if !(1..layers).contains(&split["gpu_layers"].as_u64()?)
        || split["layers"].as_u64()? != layers
        || split["host_bytes"].as_u64()? > available
        || !(unified_metal(placement) && placement["mode"] == "partial")
            && split["device_bytes"].as_u64()? > placement["budget_bytes"].as_u64()?
    {
        return None;
    }
    Some(Chosen { tokens, kv: (kv.is_none() && code == "fits_with_kv").then(|| format.to_owned()), may_page: false })
}

// Runner 1.26 Inkling reports the selected backend even when both names are
// null. A rejected device plan can remain in the report beside a host verdict.
fn fit_gpu(raw: &Value) -> Option<&str> {
    let placement = &raw["plans"]["device"]["placement"];
    let name = raw["machine"]["gpu"].as_str().filter(|s| !s.trim().is_empty());
    if raw["verdict"]["plan"] != "device" {
        return if placement["mode"] == "cpu" { None } else { name };
    }
    name.or_else(|| placement["device"].as_str().filter(|s| !s.trim().is_empty())).or_else(|| match placement["backend"].as_str()? {
        "metal" => Some("Metal"),
        "cuda" => Some("CUDA"),
        _ => None,
    })
}

fn expert_refusal(raw: &Value) -> Option<&'static str> {
    let model = &raw["model"];
    if model["architecture"] == "nemochonk" {
        Some("NemoChonk places its experts by a plan of its own and does not read --cpu-moe")
    } else if model["sparse"] != true || model["experts"].as_i64().unwrap_or(0) <= 0 {
        Some("this model has no expert banks to keep on the CPU")
    } else if raw["notes"].as_array().is_some_and(|notes| notes.iter().any(|note| note["code"] == "runs_on_cpu")) {
        Some("Runner keeps this model on the CPU already")
    } else if fit_gpu(raw).is_none() {
        Some("Runner sees no GPU here, so the expert banks are on the CPU already")
    } else {
        None
    }
}

/// What a start of `profile` would be refused for by the fit's facts about the model and the computer, field by
/// field: what Runner would otherwise do without in silence, or refuse to load. Read in Runner 1.26.0's source.
pub fn gates(profile: &Profile, raw: &Value) -> Vec<(&'static str, String)> {
    use crate::profile::DraftSource;
    if let Some(why) = qwen_gate(raw) {
        return vec![("server.gpu", why.to_owned())];
    }
    let model = &raw["model"];
    let Some(arch) = model["architecture"].as_str() else {
        let why = raw["refusal"]["message"].as_str().unwrap_or("it gave no facts about the model");
        return profile.gated().into_iter().map(|f| (f, format!("the fit could not read the model: {why}"))).collect();
    };
    let mut out = vec![];
    if profile.qwen4_extended_context() {
        let n = profile.context_tokens().map(u64::from);
        let context = &raw["context"];
        if arch != "qwen4exp" || context["effective"].as_u64() != n || context["trained"].as_u64() < n || context["cap"].as_u64() < n {
            out.push((
                "server.qwen4_extended_context",
                "Runner did not confirm the requested Qwen4 context within its trained limit".into(),
            ));
        }
    }
    if profile.inkling2_cuda() && arch != "inkling2_loop" {
        out.push((
            "server.inkling2_cuda",
            format!("Runner reads {} for Inkling 2 Mini only, and this model is {arch}", crate::profile::INKLING2_CUDA),
        ));
    }
    if profile.cpu_moe().is_some()
        && let Some(reason) = expert_refusal(raw)
    {
        out.push(("server.cpu_moe", reason.into()));
    }
    let declared = model["nextn_blocks_declared"].as_i64().unwrap_or(0);
    let refused_mtp = || {
        let gate = raw["gates"].as_array().into_iter().flatten().find(|g| g["code"] == "mtp_partial_split");
        let refusal = Some(&raw["refusal"]).filter(|r| r["message"].as_str().is_some_and(|m| m.contains("mtp")));
        gate.or(refusal).and_then(|g| g["message"].as_str()).map(str::to_owned)
    };
    match profile.draft().map(|d| &d.source) {
        Some(DraftSource::Mtp) if declared != 1 => out.push((
            "server.draft",
            format!("Runner drafts from exactly one predictor block of the model, and this one declares {declared}"),
        )),
        Some(DraftSource::MtpFile(_)) if arch == "inkling2_loop" || arch == "nemochonk" => {
            out.push(("server.draft", format!("Runner takes no predictor head from another file for {arch}")))
        }
        Some(DraftSource::MtpFile(_)) if declared != 0 => {
            out.push(("server.draft", "the model carries a predictor block of its own: the source is mtp".into()))
        }
        Some(DraftSource::Mtp | DraftSource::MtpFile(_)) => {
            if let Some(why) = refused_mtp() {
                out.push(("server.draft", why));
            }
        }
        _ => {}
    }
    if profile.reserve_ram().is_some() && arch == "inkling2_loop" {
        out.push(("limits.reserve_ram_pct", "Runner applies no RAM reserve to Inkling 2 Mini".into()));
    }
    out
}

fn unavailable(field: &str, why: impl std::fmt::Display) -> ApiError {
    ApiError::new(Code::OptionUnavailable, format!("{field}: {why}")).with("field", field)
}

/// The questions a start asks the Runner it is about to run, in the environment it runs it in, before it claims a
/// port: the context, when that is `auto`, and the fields Runner would do without in silence. None are asked for
/// a profile that sets neither. Refused, naming the field, when a field cannot be kept or checked.
pub fn plan_start(
    binary: &Path,
    version: &str,
    env: &Env,
    limits: &Limits,
    profile: &Profile,
    cancelled: &dyn Fn() -> bool,
) -> Result<Option<Chosen>, ApiError> {
    let auto = profile.context_is_auto();
    let gated = profile.gated();
    if !auto && gated.is_empty() {
        return Ok(None);
    }
    let field = gated.first().copied().filter(|_| !auto).unwrap_or("server.context");
    let (chosen, raw) = profile_plan(binary, version, env, limits, profile, cancelled).map_err(|why| match why {
        NoRunner::Missing(m, _) => unavailable(field, format!("could not be checked with Runner {version}: {}", m.message)),
        NoRunner::Error(e) if matches!(e.code, Code::CpuUnsupported | Code::Cancelled) => e,
        NoRunner::Error(e) => unavailable(field, format!("could not be checked with Runner {version}: {}", e.message)),
    })?;
    if let Some((field, why)) = gates(profile, &raw).into_iter().next() {
        return Err(unavailable(field, why));
    }
    Ok(chosen)
}

/// Use the same context and cache selection for launch, resume, the editor and a fit preview.
/// Keep the last answer so that estimates describe the selected size without asking twice.
fn profile_plan(
    binary: &Path,
    version: &str,
    env: &Env,
    limits: &Limits,
    profile: &Profile,
    cancelled: &dyn Fn() -> bool,
) -> Result<(Option<Chosen>, Value), NoRunner> {
    profile_plan_steps(binary, version, env, limits, profile, cancelled, &mut |_, _, _| {})
}

/// `profile_plan`, telling `tell` of every question asked: the context it asked at (None for Runner's own
/// default), Runner's answer, and for an automatic context whether it takes that size. A fixed context is started
/// as it is asked, whatever the answer (what does not fit on the card runs on the CPU), so that is None for one.
fn profile_plan_steps(
    binary: &Path,
    version: &str,
    env: &Env,
    limits: &Limits,
    profile: &Profile,
    cancelled: &dyn Fn() -> bool,
    tell: &mut Tell<'_>,
) -> Result<(Option<Chosen>, Value), NoRunner> {
    let auto = profile.context_is_auto();
    let ask = |args| {
        if cancelled() {
            return Err(NoRunner::Error(ApiError::new(Code::Cancelled, "the fit was cancelled")));
        }
        let raw = run_fit(binary, args, env, &profile.environment(), limits, version, cancelled)
            .map_err(NoRunner::Error)?
            .map_err(|m| NoRunner::Missing(m, Some(version.to_string())))?;
        if let Some(path) = raw["path"].as_str()
            && Path::new(path) != profile.model_path()
            && (!Path::new(path).is_absolute() || normalized_path(Path::new(path)) != normalized_path(profile.model_path()))
        {
            return Err(NoRunner::Error(ApiError::new(Code::InvalidRequest, "Runner reported a different model file")));
        }
        Ok(raw)
    };
    let kv = profile.kv().filter(|k| *k != "auto");
    let (chosen, raw) = if auto {
        let mut limit: Option<u32> = None;
        let mut found = None;
        // Every answer by the size it was asked at, so that the answer kept is the one for the size chosen.
        let mut answers: Vec<(u32, Value)> = vec![];
        // Learn the training and runtime limits from each answer that reports them.
        // At most one question for each preset and one for the trained context, whatever Runner answers.
        while answers.len() <= LADDER.len()
            && let Some(step) = auto_sizes(limit).into_iter().find(|s| !answers.iter().any(|(asked, _)| asked == s))
        {
            let mut raw = ask(profile.fit_arguments_at(step))?;
            // The runtime cap may be lower than the training window. An
            // over-limit refusal can contain no metadata at all.
            let reported = ["trained", "cap"].iter().filter_map(|k| raw["context"][*k].as_u64()).filter(|n| *n > 0).min();
            if let Some(n) = reported {
                limit = Some(n.min(u64::from(limit.unwrap_or(u32::MAX))) as u32);
            }
            let above = limit.is_some_and(|t| step > t);
            let mut fits = if above { None } else { fits_at(&raw, kv) };
            // Inkling reports byte counts for the requested cache, even when
            // the verdict suggests a different one. Measure that choice too.
            if let Some(Some(ref format)) = fits
                && raw["model"]["architecture"] == "inkling2_loop"
            {
                let mut args = profile.fit_arguments_at(step);
                args.extend(["--kv".into(), format.into()]);
                raw = ask(args)?;
                if fits_at(&raw, Some(format)).is_none() {
                    fits = None;
                }
            }
            answers.push((step, raw));
            if let Some(ask_kv) = fits {
                found = Some(Chosen { tokens: step, kv: ask_kv, may_page: false });
                break;
            }
        }
        let smallest = limit.map_or(PAGE_FALLBACK, |t| t.min(PAGE_FALLBACK));
        let eligible = |step: u32| limit.is_none_or(|t| step <= t);
        let split = || answers.iter().filter(|(step, _)| eligible(*step)).find_map(|(step, raw)| measured_split(raw, *step, kv));
        let chosen = found.or_else(split).unwrap_or_else(|| {
            let native = answers.iter().any(|(_, raw)| direct_placement(raw).is_some());
            Chosen { tokens: smallest, kv: (kv.is_none() && !native).then(|| "q8".to_string()), may_page: true }
        });
        for (step, raw) in &answers {
            if eligible(*step) {
                tell(Some(*step), raw, Some(!chosen.may_page && *step == chosen.tokens));
            }
        }
        let last = match answers.iter().position(|(asked, _)| *asked == chosen.tokens) {
            Some(i) => answers.swap_remove(i).1,
            None => answers.pop().map_or(Value::Null, |(_, raw)| raw),
        };
        (Some(chosen), last)
    } else {
        let raw = ask(profile.fit_arguments())?;
        tell(profile.context_tokens(), &raw, None);
        (None, raw)
    };
    Ok((chosen, raw))
}

/// The parameters of `profile.options`: a saved profile by its id, or a draft as `profile.save` takes it, which is
/// read and not written.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OptionsAsk {
    #[serde(default)]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub profile: Option<Value>,
}

/// The fields of a profile in the editor's order, and the choices of those that have a list.
const FIELDS: [&str; 23] = [
    "model.path",
    "server.context",
    "server.kv",
    "server.slots",
    "server.idle_unload_s",
    "server.gpu",
    "server.cpu_moe",
    "server.lora",
    "server.adapters",
    "server.draft",
    "server.reasoning",
    "server.inkling2_cuda",
    "server.qwen4_extended_context",
    "limits.reserve_vram_pct",
    "limits.reserve_ram_pct",
    "limits.vram_priority",
    "trust.require_signed",
    "trust.public_key",
    "trust.bundle",
    "request_defaults.enable_thinking",
    "request_defaults.preserve_thinking",
    "request_defaults.reasoning_effort",
    "request_defaults.confirm_below",
];

const HARNESS: &str = "sent by the harness with each request, if it sends it; Runner takes or refuses it then";

fn option(available: &str, reason: Option<String>) -> Value {
    json!({"available": available, "reason": reason})
}

/// Which options the selected Runner and the model offer for `profile`, from the fit for the chosen context, and what
/// a start of it would be refused for now. Starts nothing, writes nothing, and asks nothing of the network.
pub fn options(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    profile: &Profile,
    revision: Option<u64>,
    cancel: &dyn Fn() -> bool,
) -> Result<Value, ApiError> {
    use crate::profile::DraftSource;
    let profile = &cached_profile(profile, env);
    // What would stop a start before any question: no Runner to run, or no model file. Said as the start says it.
    let mut stops: Option<Value> = None;
    let (version, raw, why): (Option<String>, Option<Value>, Option<String>) =
        match fit_runner(paths, env, limits, profile.min_runner.as_deref()) {
            Err(NoRunner::Error(e)) => return Err(e),
            Err(NoRunner::Missing(m, rv)) => {
                let field = if m.code == "runner_too_old" { "min_runner" } else { "runner" };
                stops = Some(json!({"field": field, "code": m.code, "reason": m.message}));
                (rv, None, Some(m.message))
            }
            Ok((binary, version)) => {
                if !profile.model_path().is_file() {
                    let why = format!("there is no model file at {}", profile.model_path().display());
                    stops = Some(json!({"field": "model.path", "code": "model_not_found", "reason": why}));
                    (Some(version), None, Some(why))
                } else {
                    match profile_plan(&binary, &version, env, limits, profile, cancel) {
                        Ok((_, raw)) => (Some(version), Some(raw), None),
                        Err(NoRunner::Missing(m, _)) => (Some(version), None, Some(m.message)),
                        Err(NoRunner::Error(e)) => return Err(e),
                    }
                }
            }
        };
    let unknown = |what: &str| {
        let why = why.clone().unwrap_or_else(|| "the fit did not say".into());
        option("unknown", Some(format!("{what}: {why}")))
    };
    let raw_model = raw.as_ref().map(|r| &r["model"]).filter(|m| m["architecture"].is_string());
    let arch = raw_model.and_then(|m| m["architecture"].as_str()).unwrap_or("");
    // What the gates say of the profile as it is, and of each choice a field could take instead.
    let gate_of = |field: &str| -> Option<String> {
        let raw = raw.as_ref()?;
        gates(profile, raw).into_iter().find(|(f, _)| *f == field).map(|(_, why)| why)
    };
    let mut fields = vec![];
    for field in FIELDS {
        let mut entry = match field {
            "model.path" if profile.model_path().is_file() => option("yes", None),
            "model.path" => option("no", Some(format!("there is no model file at {}", profile.model_path().display()))),
            "server.context" => {
                let mut e = option("yes", None);
                e["choices"] =
                    json!([{"value": "fixed", "available": "yes", "reason": null}, {"value": "auto", "available": "yes", "reason": null}]);
                e
            }
            "server.kv" => {
                let flat = raw.as_ref().map(|r| &r["estimate"]["kv_flat_bytes"]).filter(|f| f.is_object());
                let mut choices = vec![json!({"value": "auto", "available": "yes", "reason": null})];
                for k in KV_ORDER {
                    let c = match flat {
                        None => unknown("the cache formats this model takes are not known"),
                        Some(f) => match f.get(k) {
                            Some(Value::Null) => option("no", Some(format!("Runner has no {k} cache for this model"))),
                            Some(_) => option("yes", None),
                            None => {
                                let own: Vec<&str> = f.as_object().map(|o| o.keys().map(String::as_str).collect()).unwrap_or_default();
                                option(
                                    "unknown",
                                    Some(format!(
                                        "Runner sizes a cache of its own for {arch} ({}), and its fit does not say how it takes {k}",
                                        own.join(", ")
                                    )),
                                )
                            }
                        },
                    };
                    choices.push(json!({"value": k, "available": c["available"], "reason": c["reason"]}));
                }
                let mut e = option("yes", None);
                e["choices"] = json!(choices);
                e
            }
            "server.idle_unload_s" if profile.slots() > 1 => option("no", Some("works with one slot only".into())),
            "server.gpu" => {
                let mut e = option("yes", None);
                e["choices"] = json!(["auto", "off", "layers"].map(|v| json!({"value": v, "available": "yes", "reason": null})));
                e
            }
            "server.cpu_moe" => {
                let mut e = if profile.is_cpu_only() {
                    option("no", Some("places expert banks beside a GPU, and gpu is off".into()))
                } else if raw_model.is_none() {
                    unknown("whether the model has expert banks")
                } else if let Some(reason) = raw.as_ref().and_then(expert_refusal) {
                    option("no", Some(reason.into()))
                } else {
                    option("yes", None)
                };
                let a = e["available"].clone();
                e["choices"] = json!(["all", "auto", "layers"].map(|v| json!({"value": v, "available": a, "reason": null})));
                e
            }
            "server.lora" if profile.has_adapters() => option("no", Some("excludes server.adapters".into())),
            "server.lora" => option(
                "unknown",
                Some("Runner checks an adapter against the model when it loads it, and refuses the load if it does not match".into()),
            ),
            "server.adapters" if profile.has_lora() => option("no", Some("excludes server.lora".into())),
            "server.adapters" if !profile.is_cpu_only() => option("no", Some("Runner applies them on the CPU only: set gpu to off".into())),
            "server.draft" => {
                let declared = raw_model.and_then(|m| m["nextn_blocks_declared"].as_i64());
                let mtp = match (raw_model, declared) {
                    (None, _) => unknown("whether the model has a predictor block"),
                    (_, _) if arch == "inkling2_loop" => {
                        option("no", Some("Runner drafts from no predictor block of Inkling 2 Mini".into()))
                    }
                    (_, Some(1)) => match profile.draft().map(|d| &d.source) {
                        Some(DraftSource::Mtp) => {
                            gate_of("server.draft").map_or_else(|| option("yes", None), |why| option("no", Some(why)))
                        }
                        _ => option("yes", None),
                    },
                    (_, n) => option(
                        "no",
                        Some(format!(
                            "Runner drafts from exactly one predictor block of the model, and this one declares {}",
                            n.unwrap_or(0)
                        )),
                    ),
                };
                let mtp_file = match (raw_model, declared) {
                    (None, _) => unknown("whether the model has a predictor block"),
                    (_, _) if arch == "inkling2_loop" || arch == "nemochonk" => {
                        option("no", Some(format!("Runner takes no predictor head from another file for {arch}")))
                    }
                    (_, Some(n)) if n != 0 => {
                        option("no", Some("the model carries a predictor block of its own: the source is mtp".into()))
                    }
                    _ => match profile.draft().map(|d| &d.source) {
                        Some(DraftSource::MtpFile(_)) => {
                            gate_of("server.draft").map_or_else(|| option("yes", None), |why| option("no", Some(why)))
                        }
                        _ => option("unknown", Some("Runner checks the head's file against the model when it is asked with it".into())),
                    },
                };
                let model = option(
                    "unknown",
                    Some("Runner checks a draft model when it loads it, and goes on without it when it does not match".into()),
                );
                let lookup = option("yes", None);
                let choices: Vec<Value> = [("model", model), ("mtp", mtp), ("mtp_file", mtp_file), ("lookup", lookup)]
                    .into_iter()
                    .map(|(v, c)| json!({"value": v, "available": c["available"], "reason": c["reason"]}))
                    .collect();
                let mut e = option("yes", None);
                e["choices"] = json!(choices);
                e
            }
            "server.qwen4_extended_context" if raw_model.is_none() => unknown("the model's architecture"),
            "server.qwen4_extended_context" if arch != "qwen4exp" => option("no", Some("Requires Qwen4 sparse attention".into())),
            "server.inkling2_cuda" if raw_model.is_none() => unknown("the model's architecture"),
            "server.inkling2_cuda" if arch != "inkling2_loop" => option(
                "no",
                Some(format!("Runner reads {} for Inkling 2 Mini only, and this model is {arch}", crate::profile::INKLING2_CUDA)),
            ),
            "limits.reserve_ram_pct" if raw_model.is_none() => unknown("the model's architecture"),
            "limits.reserve_ram_pct" if arch == "inkling2_loop" => {
                option("no", Some("Runner applies no RAM reserve to Inkling 2 Mini".into()))
            }
            "trust.require_signed" | "trust.bundle" => option("yes", Some("needs trust.public_key".into())),
            "request_defaults.reasoning_effort" => {
                let mut e = option("unknown", Some(HARNESS.into()));
                e["choices"] = json!(
                    ["none", "minimal", "low", "medium", "high", "xhigh", "max", "off"]
                        .map(|v| json!({"value": v, "available": "unknown", "reason": null}))
                );
                e
            }
            f if f.starts_with("request_defaults.") => option("unknown", Some(HARNESS.into())),
            _ => option("yes", None),
        };
        if entry.get("choices").is_none() {
            entry["choices"] = Value::Null;
        }
        let mut row = json!({"field": field});
        for k in ["available", "reason", "choices"] {
            row[k] = entry[k].clone();
        }
        fields.push(row);
    }
    // What a start would be refused for now, as the start asks it: the same gates, or the same "could not be
    // checked" when the fit cannot answer.
    let problems: Vec<Value> = match (&raw, stops) {
        (_, Some(stop)) => vec![stop],
        (Some(raw), None) => {
            gates(profile, raw).into_iter().map(|(f, why)| json!({"field": f, "code": "option_unavailable", "reason": why})).collect()
        }
        (None, None) => {
            let why = why.clone().unwrap_or_default();
            let mut names = profile.gated();
            if profile.context_is_auto() {
                names.insert(0, "server.context");
            }
            names
                .into_iter()
                .take(1)
                .map(|f| json!({"field": f, "code": "option_unavailable", "reason": format!("could not be checked: {why}")}))
                .collect()
        }
    };
    let model = raw_model.map(|m| {
        json!({"architecture": m["architecture"], "layers": m["layers"], "experts": m["experts"],
            "nextn_blocks_declared": m["nextn_blocks_declared"],
            "trained_context": raw.as_ref().map_or(Value::Null, |r| r["context"]["trained"].clone())})
    });
    let fit_answer = raw.as_ref().map(|r| interpret_fit_v1(Value::Null, String::new(), vec![], r.clone())["answer"].clone());
    Ok(json!({
        "profile_id": profile.profile_id,
        "revision": revision,
        "runner_version": version,
        "model": model,
        "fit_answer": fit_answer,
        "fields": fields,
        "problems": problems,
    }))
}

// ------------------------------------------------------------ before a download

/// A model on the Hub, and the settings that change the answer.
///
/// The settings mean what they mean in a profile's `server`, and become Runner's flags by the profile's own
/// code: the answer is for what a start with the same settings asks of Runner, in the same environment. A
/// context of `auto` is chosen at each start from questions like this one, so this one asks for a number.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Ask {
    /// `owner/repo` or `owner/repo:TAG`, as Runner's `--pull` takes it.
    pub model: String,
    /// A number of tokens, or `auto`.
    #[serde(default)]
    pub context: Option<Value>,
    #[serde(default)]
    pub kv: Option<String>,
    #[serde(default)]
    pub slots: Option<u32>,
    /// `auto`, `off`, or a number of layers.
    #[serde(default)]
    pub gpu: Option<Value>,
    #[serde(default)]
    pub cpu_moe: Value,
    #[serde(default)]
    pub inkling2_cuda: Value,
    /// The desktop's file picker uses the same planning path before and after a download.
    #[serde(default)]
    preview: Option<CatalogPreview>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
struct CatalogPreview {
    context: Value,
    #[serde(default)]
    cuda_opt_in: bool,
    #[serde(default)]
    qwen4_extended_context: bool,
}

impl CatalogPreview {
    fn file(&self, path: PathBuf) -> PreviewAsk {
        PreviewAsk {
            path: Some(path),
            profile_id: None,
            context: Some(self.context.clone()),
            cuda_opt_in: self.cuda_opt_in,
            qwen4_extended_context: self.qwen4_extended_context,
            inkling2_cuda: false,
        }
    }
}

/// What a profile check says of `server.x`, said of `x`.
fn as_request(e: ApiError) -> ApiError {
    let field = e.details.get("field").and_then(Value::as_str).unwrap_or("").trim_start_matches("server.").to_string();
    ApiError::new(Code::InvalidRequest, e.message.trim_start_matches("server.")).with("field", field)
}

impl Ask {
    /// The settings as a profile's `server`.
    fn server(&self) -> Result<Value, ApiError> {
        let wrong = |field: &str, why: &str| ApiError::new(Code::InvalidRequest, format!("{field}: {why}")).with("field", field);
        let context = match &self.context {
            None => Value::Null,
            Some(Value::String(s)) if s == "auto" => {
                return Err(wrong("context", "auto is chosen at each start from questions like this one: ask with a number of tokens"));
            }
            Some(n @ Value::Number(_)) => json!({"mode": "fixed", "tokens": n}),
            Some(_) => return Err(wrong("context", "is a number of tokens")),
        };
        let gpu = match &self.gpu {
            None => Value::Null,
            Some(Value::String(s)) if s == "auto" || s == "off" => json!({"mode": s}),
            Some(n @ Value::Number(_)) => json!({"mode": "layers", "layers": n}),
            Some(_) => return Err(wrong("gpu", "is auto, off or a number of layers")),
        };
        Ok(json!({
            "context": context,
            "kv": self.kv,
            "slots": self.slots,
            "gpu": gpu,
            "cpu_moe": self.cpu_moe,
            "inkling2_cuda": self.inkling2_cuda,
        }))
    }

    /// The same question as a profile whose model is at `path`.
    fn profile(&self, path: &Path) -> Result<Profile, ApiError> {
        let doc = json!({"schema": PROFILE_SCHEMA, "profile_id": "fit", "model": {"path": path}, "server": self.server()?});
        Profile::parse("fit", &doc.to_string()).map_err(as_request)
    }

    fn question(&self) -> Value {
        json!({
            "model": self.model,
            "revision": null,
            "files": null,
            "context": self.context,
            "kv": self.kv,
            "slots": self.slots.unwrap_or(1),
            "gpu": self.gpu,
            "cpu_moe": self.cpu_moe,
            "inkling2_cuda": self.inkling2_cuda,
        })
    }
}

/// What a question's folder is called: a word this program gives, and only this program.
const FOLDER: &str = "fit-";

fn ours(name: &str) -> bool {
    name.strip_prefix(FOLDER).is_some_and(|h| h.len() == 16 && h.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')))
}

/// The folder of one question, under the supervisor's own. It goes when the question ends, however it ends.
struct Folder(PathBuf);

impl Folder {
    fn new(paths: &Paths) -> Result<Self, Stop> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let all = paths.fit();
        match DirBuilder::new().mode(0o700).create(&all) {
            Err(e) if e.kind() != std::io::ErrorKind::AlreadyExists => return Err(hub::kept(e)),
            _ => {}
        }
        let own = all.symlink_metadata().is_ok_and(|m| m.is_dir() && m.uid() == nix::unistd::geteuid().as_raw());
        if !own {
            return Err(Stop::Failed(ApiError::new(Code::Internal, format!("{} is not a folder of this user's own", all.display()))));
        }
        let seed =
            SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_nanos() as u64 ^ (u64::from(std::process::id()) << 40);
        for _ in 0..8 {
            let at = all.join(format!("{FOLDER}{:016x}", seed.wrapping_add(NEXT.fetch_add(1, SeqCst).wrapping_mul(0x9e37_79b9_7f4a_7c15))));
            match DirBuilder::new().mode(0o700).create(&at) {
                Ok(()) => return Ok(Self(at)),
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(hub::kept(e)),
            }
        }
        Err(Stop::Failed(ApiError::new(Code::Internal, format!("no new folder could be made in {}", all.display()))))
    }

    /// A new file in it. Nothing that was there before is opened.
    fn file(&self, name: &str) -> Result<File, Stop> {
        OpenOptions::new().read(true).write(true).create_new(true).mode(0o600).open(self.0.join(name)).map_err(hub::kept)
    }
}

impl Drop for Folder {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

/// What questions that were cut off left behind, at the next start: folders with a name a question gives, and
/// only there. Anything else in that place is somebody's and stays.
pub fn clean(paths: &Paths) {
    let all = paths.fit();
    if !all.symlink_metadata().is_ok_and(|m| m.is_dir()) {
        return;
    }
    for e in std::fs::read_dir(&all).into_iter().flatten().flatten() {
        if e.file_type().is_ok_and(|t| t.is_dir()) && e.file_name().to_str().is_some_and(ours) {
            let _ = std::fs::remove_dir_all(e.path());
        }
    }
}

/// How much of the parts Runner's cache does not hold yet, by its own listing: a part is there when the cache
/// has a file of that repository, under that path and of that size. None when the sum of the Hub's sizes is
/// larger than a number holds.
pub fn still_to_fetch(repo: &str, parts: &[(String, u64)], models: &Value) -> Option<u64> {
    let dashed = repo.replace('/', "--");
    let there = |name: &str, size: u64| {
        models
            .as_array()
            .into_iter()
            .flatten()
            .filter(|m| m["repo"].as_str().is_some_and(|r| r == repo || r == dashed))
            .flat_map(|m| m["files"].as_array().into_iter().flatten())
            .any(|f| f["relative_path"].as_str() == Some(name) && f["size_bytes"].as_u64() == Some(size))
    };
    parts.iter().filter(|(name, size)| !there(name, *size)).try_fold(0u64, |total, (_, size)| total.checked_add(*size))
}

/// Whether a header was cut where Runner looked: then `unreadable` means "fetch more".
fn cut_short(raw: &Value) -> bool {
    raw["verdict"]["code"] == "will_not_load" && raw["refusal"]["code"] == "unreadable"
}

/// Ask whether a model on the Hub would fit on this computer, from the first bytes of each of its files
/// Runner, its version and its environment are those a start would use. `cancel` ends it, as
/// when its client goes away, and its folder goes with it.
pub fn check_model(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    hub: &Hub,
    ask: &Ask,
    running: Vec<String>,
    cancel: &dyn Fn() -> bool,
) -> Result<Value, ApiError> {
    let spec = hub::parse_spec(&ask.model)?;
    // The settings are looked at before anybody is asked anything.
    ask.profile(Path::new("/fit.gguf"))?;
    if let Some(settings) = &ask.preview {
        if ask.context.is_some()
            || ask.kv.is_some()
            || ask.slots.is_some()
            || ask.gpu.is_some()
            || !ask.cpu_moe.is_null()
            || !ask.inkling2_cuda.is_null()
        {
            return Err(ApiError::new(Code::InvalidRequest, "a catalogue preview cannot also set manual fit options"));
        }
        preview_profile(paths, &settings.file("/fit.gguf".into()))?;
    }
    let mut question = ask.question();
    let incomplete = |q: &Value, rv: Option<String>, m: Missing| {
        let mut v = incomplete_fit(q.clone(), rv, running.clone(), m.code, m.message, m.part);
        v["source"] = json!("header");
        v
    };
    let (binary, version) = match fit_runner(paths, env, limits, None) {
        Ok(r) => r,
        Err(NoRunner::Missing(m, rv)) => return Ok(incomplete(&question, rv, m)),
        Err(NoRunner::Error(e)) => return Err(e),
    };
    let stopped = |s: Stop, q: &Value| match s {
        Stop::Cancelled => Err(ApiError::new(Code::Cancelled, "the question was taken back")),
        Stop::Missing(m) => Ok(incomplete(q, Some(version.clone()), m)),
        Stop::Failed(e) => Err(e),
    };
    let stall = limits.download_stall;
    let listing = match hub::list(hub, env, stall, BODY_MAX, &spec.repo, cancel) {
        Ok(l) => l,
        Err(s) => return stopped(s, &question),
    };
    question["revision"] = json!(listing.revision);
    let parts = match hub::select(&listing.names(), spec.tag.as_deref()) {
        Ok(p) => p,
        Err(m) => return stopped(m.into(), &question),
    };
    question["files"] = json!(parts);
    let Some(names) = parts.iter().map(|p| hub::local_name(p)).collect::<Option<Vec<&str>>>() else {
        let m = Missing::new("not_found", "a file of this model has a name that is not kept here: only plain names that end in .gguf are");
        return stopped(m.into(), &question);
    };
    let sizes: Vec<Option<u64>> = parts.iter().map(|p| listing.size_of(p)).collect();
    let folder = match Folder::new(paths) {
        Ok(f) => f,
        Err(s) => return stopped(s, &question),
    };
    let mut files = match names.iter().map(|n| folder.file(n)).collect::<Result<Vec<File>, Stop>>() {
        Ok(f) => f,
        Err(s) => return stopped(s, &question),
    };
    let (mut have, mut whole) = (vec![0u64; parts.len()], vec![false; parts.len()]);
    for upto in limits.header_steps {
        for i in 0..parts.len() {
            let to = sizes[i].map_or(upto, |s| s.min(upto));
            if !whole[i] && have[i] < to {
                match hub::fetch_range(hub, env, stall, &spec.repo, &listing.revision, &parts[i], (have[i], to), &mut files[i], cancel) {
                    Ok(f) => (have[i], whole[i]) = (f.have, f.whole),
                    Err(s) => return stopped(s, &question),
                }
            }
            whole[i] |= sizes[i].is_some_and(|s| have[i] >= s);
        }
        if cancel() {
            return stopped(Stop::Cancelled, &question);
        }
        let profile = ask.profile(&folder.0.join(names[0]))?;
        // Inkling's device planner decodes weights. A partial GGUF can
        // answer only the CPU question. Keep the downloaded bytes pinned.
        let partial = !whole.iter().all(|w| *w);
        let mut header_env = env.clone();
        if partial {
            header_env.insert("RUNNER_INKLING2_METAL".into(), "0".into());
        }
        let raw = match run_fit(&binary, profile.fit_arguments(), &header_env, &profile.environment(), limits, &version, cancel)? {
            Ok(raw) => raw,
            Err(m) => return stopped(m.into(), &question),
        };
        if cut_short(&raw) && !whole.iter().all(|w| *w) {
            continue;
        }
        // The first read established that every header is present. Reuse these exact files
        // for the whole ladder and any CUDA probe, without fetching a second revision.
        let mut v = if let Some(settings) = &ask.preview {
            let mut file = settings.file(folder.0.join(names[0]));
            let cpu_only = partial && raw["model"]["architecture"] == "inkling2_loop";
            if cpu_only {
                file.cuda_opt_in = false;
            }
            let mut answer = preview(paths, &header_env, limits, &file, running, cancel)?;
            if cpu_only {
                answer["header_cpu_only"] = json!(true);
                answer["cuda_opt_in"] = json!(false);
            }
            for k in ["model", "revision", "files"] {
                answer["question"][k] = question[k].take();
            }
            if let Some(fields) = answer["question"].as_object_mut() {
                fields.remove("model_path");
                fields.remove("profile_id");
            }
            // The temporary header file disappears after this check. Only the
            // basename of the first part is known until Runner downloads it.
            if let Some(args) = answer.pointer_mut("/launch/arguments").and_then(Value::as_array_mut)
                && let Some(model) = args.iter_mut().skip_while(|word| **word != "-m").nth(1)
            {
                *model = json!(format!("MODEL_DIR/{}", names[0]));
            }
            if let Some(fields) = answer["fit"].as_object_mut() {
                fields.remove("path");
            }
            answer
        } else {
            interpret_fit_v1(question, version, running, raw)
        };
        drop((files, folder));
        v["source"] = json!("header");
        v["header_bytes"] = json!(have.iter().sum::<u64>());
        let (download, free) = download_here(paths, env, limits, &spec.repo, &parts, &sizes);
        v["download_bytes"] = json!(download);
        v["free_disk_bytes"] = json!(free);
        v["disk_short"] = json!(download.zip(free).map(|(need, available)| available < need));
        return Ok(v);
    }
    let most = limits.header_steps.last().copied().unwrap_or(0) >> 20;
    let why = format!("the model's header is longer than the first {most} MiB of each file, the most that is fetched before a download");
    stopped(Missing::new("header_too_large", why).into(), &question)
}

/// What is still to fetch, and whether the cache's disk has room for it. Not known when the Hub
/// gives no size, or Runner gives no listing.
fn download_here(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    repo: &str,
    parts: &[String],
    sizes: &[Option<u64>],
) -> (Option<u64>, Option<u64>) {
    let Ok(cached) = inventory(paths, env, limits, false) else { return (None, None) };
    let listed = parts.iter().zip(sizes).map(|(p, s)| Some((p.clone(), (*s)?))).collect::<Option<Vec<_>>>();
    let need = listed.and_then(|items| still_to_fetch(repo, &items, &cached["models"]));
    (need, cached["free_disk_bytes"].as_u64())
}

/// Return a human explanation when `fit_view` is a confirmed insufficient-memory verdict, or `None` when the
/// profile fits or the memory fit is unknown or incomplete.
pub fn confirmed_insufficient_memory(fit_view: &Value) -> Option<String> {
    match fit_view["answer"].as_str()? {
        "does_not_fit" => Some("Runner reports that the profile does not fit in available memory".into()),
        "pages" => Some("Runner reports that the profile exceeds available memory and would page from disk".into()),
        "will_not_load" => match fit_view["fit"]["refusal"]["code"].as_str() {
            Some("no_memory" | "mtp_partial_split") => {
                Some(fit_view["fit"]["refusal"]["message"].as_str().unwrap_or("insufficient memory to load").to_string())
            }
            _ => None,
        },
        _ => None,
    }
}

pub fn describe_inventory(v: &Value) -> String {
    let mut out = String::new();
    for err in v["errors"].as_array().into_iter().flatten() {
        let path = err["path"].as_str().unwrap_or("-");
        let msg = err["error"].as_str().unwrap_or("error");
        out += &format!("error: {path}: {msg}\n");
    }
    let models = v["models"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    if models.is_empty() && out.is_empty() {
        return "no cached models\n".into();
    }
    for m in models {
        let path = m["path"].as_str().unwrap_or("-");
        let repo = m["repo"].as_str().unwrap_or("-");
        let bytes = m["size_bytes"].as_u64().unwrap_or(0);
        let state = if m["complete"] == json!(true) { "complete" } else { "incomplete" };
        let aux = if m["auxiliary"] == json!(true) { " auxiliary" } else { "" };
        let used: Vec<&str> = m["used_by"].as_array().into_iter().flatten().filter_map(Value::as_str).collect();
        let used_note = if used.is_empty() { String::new() } else { format!("  used by {}", used.join(", ")) };
        out += &format!("{path}  {repo}  {bytes} bytes  {state}{aux}{used_note}\n");
    }
    out
}

pub fn describe_fit(v: &Value) -> String {
    let answer = v["answer"].as_str().unwrap_or("unknown");
    let headline = match answer {
        "fits" => "Fits on this computer".to_string(),
        "fits_with_kv" => match v["kv_format"].as_str() {
            Some(kv) => format!("Fits with KV format {kv}"),
            None => "Fits with compressed KV cache".into(),
        },
        "partial_gpu" => match (v["gpu_layers"].as_i64(), v["layers"].as_i64()) {
            (Some(g), Some(l)) => format!("Fits, {g} of {l} layers on the GPU"),
            _ => "Fits with partial GPU offload".into(),
        },
        "pages" => "Too large for memory. It would read from disk all the time".into(),
        "does_not_fit" => "Does not fit".into(),
        "will_not_load" => v["fit"]["refusal"]["message"].as_str().unwrap_or("Will not load").to_string(),
        "unknown" => {
            let note = v["fit"]["notes"].as_array().and_then(|n| n.first()).and_then(|n| n["message"].as_str());
            match note {
                Some(why) => format!("Not known: {why}"),
                None => "Not known".into(),
            }
        }
        "incomplete" => {
            let reasons: Vec<&str> = v["missing"].as_array().into_iter().flatten().filter_map(|m| m["message"].as_str()).collect();
            if reasons.is_empty() { "Incomplete".into() } else { format!("Incomplete: {}", reasons.join("; ")) }
        }
        other => other.to_string(),
    };
    let mut out = format!("{headline}\n");
    if v["source"] == "header" {
        out += "estimated from the model's header, before a download\n";
        if let Some(model) = v["question"]["model"].as_str() {
            match v["question"]["revision"].as_str() {
                // A pull is held to this revision, so it is given whole.
                Some(r) => out += &format!("model: {model} at {r}\nto fetch it: pull {model} --revision {r}\n"),
                None => out += &format!("model: {model}\n"),
            }
        }
        if let Some(n) = v["download_bytes"].as_u64() {
            out += &format!("download: {n} bytes\n");
        }
        if v["disk_short"] == json!(true) {
            out += "disk: too little free space in Runner's cache for the download\n";
        }
    }
    if let Some(ctx) = v["context"].as_i64() {
        let kv = v["kv_format"].as_str().unwrap_or("-");
        out += &format!("context: {ctx}, kv: {kv}\n");
        if let (Some(estimated), Some(asked)) = (v["kv_format"].as_str(), v["question"]["kv"].as_str())
            && asked != "auto"
            && asked != estimated
        {
            out += &format!("Runner estimated memory for KV {estimated}. You requested {asked}.\n");
        }
    }
    for gate in v["fit"]["gates"].as_array().into_iter().flatten() {
        if let Some(msg) = gate["message"].as_str() {
            out += &format!("gate: {msg}\n");
        }
    }
    for note in v["fit"]["notes"].as_array().into_iter().flatten() {
        if let Some(msg) = note["message"].as_str() {
            out += &format!("note: {msg}\n");
        }
    }
    out
}

// ------------------------------------------------------------ the Runner tab

/// A split model's parts beside its first, by Runner's names `NAME-00001-of-00003.gguf`: the bytes of the parts
/// that are there, how many it has, and whether every one is there as a regular file. A file that is no split
/// model is its own only part.
fn parts_on_disk(first: &Path) -> (Option<u64>, u64, bool) {
    let size = |p: &Path| std::fs::metadata(p).ok().filter(|m| m.is_file()).map(|m| m.len());
    let name = first.file_name().and_then(OsStr::to_str).unwrap_or("");
    let split = name.strip_suffix(".gguf").and_then(|stem| {
        let (head, of) = stem.rsplit_once("-of-")?;
        let (base, index) = head.rsplit_once('-')?;
        let digits = |s: &str| s.len() == 5 && s.bytes().all(|b| b.is_ascii_digit());
        (digits(index) && digits(of) && index == "00001").then(|| (base.to_string(), of.parse::<u64>().ok()))
    });
    match split {
        Some((base, Some(count))) if count >= 1 => {
            // The parts in order, up to the first that is not there: a name that promises many parts costs no
            // more than the parts that are there.
            let folder = first.parent().unwrap_or(Path::new("/"));
            let mut total = 0u64;
            for i in 1..=count {
                match size(&folder.join(format!("{base}-{i:05}-of-{count:05}.gguf"))) {
                    Some(n) => total = total.saturating_add(n),
                    None if i == 1 => return (None, count, false),
                    None => return (Some(total), count, false),
                }
            }
            (Some(total), count, true)
        }
        _ => match size(first) {
            Some(n) => (Some(n), 1, true),
            None => (None, 1, false),
        },
    }
}

/// The saved profiles as the tab lists them: each one's model file and context, or why it cannot be read.
fn saved_profiles(profiles_dir: &Path, env: &Env) -> Vec<Value> {
    let Ok(meta) = profiles_dir.symlink_metadata() else { return vec![] };
    if !meta.is_dir() || meta.uid() != nix::unistd::geteuid().as_raw() {
        return vec![];
    }
    let Ok(entries) = std::fs::read_dir(profiles_dir) else { return vec![] };
    let mut ids: Vec<String> = entries
        .flatten()
        .filter_map(|e| e.file_name().to_str().and_then(|s| s.strip_suffix(".json")).filter(|s| plain_name(s)).map(str::to_owned))
        .collect();
    ids.sort();
    ids.into_iter()
        .map(|id| match Profile::document(profiles_dir, &id) {
            Ok((profile, doc)) => {
                let profile = cached_profile(&profile, env);
                let path = profile.model_path();
                let context = &doc["server"]["context"];
                let context = if context["mode"] == "auto" { json!("auto") } else { context["tokens"].clone() };
                json!({
                    "profile_id": id,
                    "path": (!path.as_os_str().is_empty()).then(|| path.to_path_buf()),
                    "context": context,
                    "kv": doc["server"]["kv"],
                    "inkling2_cuda": profile.inkling2_cuda(),
                    "qwen4_extended_context": profile.qwen4_extended_context(),
                    "error": null,
                })
            }
            Err(e) => json!({"profile_id": id, "path": null, "context": null, "kv": null, "error": e.message}),
        })
        .collect()
}

/// The models this computer can run without a download, for the Runner tab's list: every complete model file of
/// Runner's download cache (not its auxiliary files), and every saved profile's model, each with the profiles that
/// use it. It asks Runner for `cached --sizes-only` and reads the profiles. It asks no fit, fetches nothing and
/// writes nothing, not even the earlier Runner copied in. Without a Runner to ask, the profiles' models are listed
/// all the same, and `errors` says why the cache is not. That a file is complete says nothing of whether it fits.
pub fn choices(paths: &Paths, env: &Env, limits: &Limits) -> Value {
    let profiles = saved_profiles(&paths.profiles(), env);
    let mut errors: Vec<Value> = vec![];
    let cached = inventory(paths, env, limits, false)
        .map_err(|e| errors.push(json!(format!("Runner's download cache could not be read: {}", e.message))))
        .ok();
    // A custom download folder does not move previously downloaded files.
    // Ask Runner for its default inventory too, only for the local picker.
    // Keep download paths, disk figures and cache management on the configured root.
    let previous = env.get(OsStr::new("RUNNER_HF_CACHE")).filter(|v| !v.is_empty()).and_then(|_| {
        let mut defaults = env.clone();
        defaults.remove(OsStr::new("RUNNER_HF_CACHE"));
        inventory(paths, &defaults, limits, false)
            .map_err(|e| errors.push(json!(format!("Runner's default cache could not be read: {}", e.message))))
            .ok()
    });
    let caches = || cached.iter().chain(previous.iter());
    let mut models: Vec<Value> = vec![];
    let mut seen: BTreeMap<PathBuf, usize> = BTreeMap::new();
    let used_by = |path: &Path| -> Vec<Value> {
        let key = normalized_path(path);
        profiles
            .iter()
            .filter(|p| p["path"].as_str().is_some_and(|q| normalized_path(Path::new(q)) == key))
            .map(|p| p["profile_id"].clone())
            .collect()
    };
    for m in caches().filter_map(|c| c["models"].as_array()).flatten() {
        let Some(path) = m["path"].as_str().filter(|p| p.starts_with('/')) else { continue };
        if m["complete"] != json!(true) || m["auxiliary"] == json!(true) {
            continue;
        }
        let path = Path::new(path);
        let key = normalized_path(path);
        if seen.contains_key(&key) {
            continue;
        }
        seen.insert(key, models.len());
        models.push(json!({
            "path": path,
            "name": path.file_name().and_then(OsStr::to_str),
            "repo": m["repo"],
            "bytes": m["size_bytes"],
            "parts": m["files"].as_array().map_or(1, |f| f.len().max(1)),
            "complete": true,
            "in_cache": true,
            "profiles": used_by(path),
        }));
    }
    for p in &profiles {
        let Some(path) = p["path"].as_str().map(Path::new) else { continue };
        if seen.contains_key(&normalized_path(path)) {
            continue;
        }
        let (bytes, parts, complete) = parts_on_disk(path);
        seen.insert(normalized_path(path), models.len());
        models.push(json!({
            "path": path,
            "name": path.file_name().and_then(OsStr::to_str),
            "repo": null,
            "bytes": bytes,
            "parts": parts,
            "complete": complete,
            "in_cache": false,
            "profiles": used_by(path),
        }));
    }
    for e in caches().filter_map(|c| c["errors"].as_array()).flatten() {
        errors.push(e["error"].as_str().map_or_else(|| e.clone(), |s| json!(s)));
    }
    json!({
        "checked_at": now(),
        "runner_version": cached.as_ref().map_or(Value::Null, |c| c["runner_version"].clone()),
        "cache_root": cached.as_ref().map_or(Value::Null, |c| c["cache_root"].clone()),
        "free_disk_bytes": cached.as_ref().map_or(Value::Null, |c| c["free_disk_bytes"].clone()),
        "total_disk_bytes": cached.as_ref().and_then(|c| disk_bytes(c["cache_root"].as_str())).map(|(_, total)| total),
        "catalog": serde_json::from_str::<Value>(include_str!("../models.json")).expect("built-in Runner catalogue"),
        "models": models,
        "profiles": profiles,
        "errors": errors,
    })
}

/// The parameters of `fit.preview`: a saved profile, or a model file as a new profile from the tab would hold it
/// (Runner's choice of cache format and GPU layers, one slot), at a context of `auto` or a number of tokens.
#[derive(Clone, Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PreviewAsk {
    /// A preference for new profiles. Resolve it only after Runner identifies the file.
    #[serde(default)]
    pub cuda_opt_in: bool,
    #[serde(default)]
    pub inkling2_cuda: bool,
    #[serde(default)]
    pub qwen4_extended_context: bool,
    #[serde(default)]
    pub profile_id: Option<String>,
    #[serde(default)]
    pub path: Option<PathBuf>,
    /// `auto` or a number of tokens. A saved profile keeps its own when it is left out; a file is asked at `auto`.
    #[serde(default)]
    pub context: Option<Value>,
}

fn preview_profile(paths: &Paths, ask: &PreviewAsk) -> Result<Profile, ApiError> {
    let wrong = |field: &str, why: &str| ApiError::new(Code::InvalidRequest, format!("{field}: {why}")).with("field", field);
    let context = match &ask.context {
        None => None,
        Some(Value::String(s)) if s == "auto" => Some(json!({"mode": "auto"})),
        Some(Value::Number(n)) if n.as_u64().is_some_and(|t| t > 0 && t <= u64::from(u32::MAX)) => {
            Some(json!({"mode": "fixed", "tokens": n}))
        }
        Some(_) => return Err(wrong("context", "is auto or a number of tokens")),
    };
    match (&ask.profile_id, &ask.path) {
        (Some(id), None) => {
            if ask.qwen4_extended_context {
                return Err(wrong("qwen4_extended_context", "a saved profile has its own setting"));
            }
            if ask.inkling2_cuda {
                return Err(wrong("inkling2_cuda", "a saved profile has its own setting"));
            }
            let (_, mut doc) = Profile::document(&paths.profiles(), id)?;
            if let Some(context) = context {
                if !doc["server"].is_object() {
                    doc["server"] = json!({});
                }
                doc["server"]["context"] = context;
            }
            Profile::parse(id, &doc.to_string())
        }
        (None, Some(path)) => {
            if !path.is_absolute() {
                return Err(wrong("path", "is an absolute path"));
            }
            let server = json!({"context": context.unwrap_or_else(|| json!({"mode": "auto"})),"inkling2_cuda":ask.inkling2_cuda,"qwen4_extended_context":ask.qwen4_extended_context});
            let doc = json!({"schema": PROFILE_SCHEMA, "profile_id": "preview", "model": {"path": path}, "server": server});
            Profile::parse("preview", &doc.to_string()).map_err(as_request)
        }
        _ => Err(ApiError::new(Code::InvalidRequest, "give profile_id or path, and only one of them")),
    }
}

/// Why `profile`'s model file cannot be asked about: the words of a fit that is `incomplete`.
fn no_model_file(profile: &Profile) -> Option<(&'static str, String)> {
    let path = profile.model_path();
    match std::fs::metadata(path) {
        Ok(m) if m.is_file() => None,
        Ok(_) => Some(("not_found", format!("no regular model file at {}", path.display()))),
        Err(e) if e.kind() == std::io::ErrorKind::PermissionDenied => {
            Some(("access_denied", format!("cannot read {}: {e}", path.display())))
        }
        Err(_) => Some(("not_found", format!("no model file at {}", path.display()))),
    }
}

/// What a start of a saved profile, or of a model file, would ask Runner and choose now, for the Runner tab's
/// preview: the fit answer of `fit.check`, and beside it `chosen`, `trained_context` and `steps`.
///
/// For an `auto` context, `steps` are the sizes asked, largest first (262144 down to 4096, none above the trained
/// context, the trained context itself when it lies between them or below them), each with Runner's answer and `auto_takes`:
/// whether a start takes it. Auto prefers full offload for layered plans, then a confirmed layer split.
/// Direct placements must fit both memory budgets. When no step qualifies, `chosen` uses `PAGE_FALLBACK`
/// (16384, or the limit when smaller) with `may_page`. For a fixed context there is one step, with
/// `auto_takes` null and `chosen` null. A start asks for that
/// context whatever the fit says.
///
/// It runs Runner's fit and nothing else: no server is started, nothing is fetched, and nothing is written, not even
/// the earlier Runner copied in. Memory in use now, by running servers too, is what Runner counts as taken.
pub fn preview(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    ask: &PreviewAsk,
    running: Vec<String>,
    cancel: &dyn Fn() -> bool,
) -> Result<Value, ApiError> {
    if !ask.cuda_opt_in {
        return preview_once(paths, env, limits, ask, running, cancel);
    }
    if ask.profile_id.is_some() || ask.inkling2_cuda {
        return Err(ApiError::new(Code::InvalidRequest, "cuda_opt_in applies only to files without an explicit GPU setting"));
    }
    let baseline = preview_once(paths, env, limits, ask, running.clone(), cancel)?;
    if baseline["cuda_opt_in"] != true {
        return Ok(baseline);
    }
    // Only the controller maps a supported opt-in to a concrete Runner option.
    let enabled = PreviewAsk { inkling2_cuda: true, cuda_opt_in: false, ..ask.clone() };
    preview_once(paths, env, limits, &enabled, running, cancel)
}

fn preview_once(
    paths: &Paths,
    env: &Env,
    limits: &Limits,
    ask: &PreviewAsk,
    running: Vec<String>,
    cancel: &dyn Fn() -> bool,
) -> Result<Value, ApiError> {
    let profile = cached_profile(&preview_profile(paths, ask)?, env);
    let mut question = profile.fit_question();
    question["inkling2_cuda"] = json!(profile.inkling2_cuda());
    question["qwen4_extended_context"] = json!(profile.qwen4_extended_context());
    question["context_mode"] = json!(if profile.context_is_auto() { "auto" } else { "fixed" });
    let empty = |v: Value| {
        let mut v = v;
        v["chosen"] = Value::Null;
        v["trained_context"] = Value::Null;
        v["steps"] = json!([]);
        v
    };
    let (binary, runner_version) = match fit_runner(paths, env, limits, profile.min_runner.as_deref()) {
        Ok(r) => r,
        Err(NoRunner::Missing(m, rv)) => return Ok(empty(incomplete_fit(question, rv, running, m.code, m.message, m.part))),
        Err(NoRunner::Error(e)) => return Err(e),
    };
    if let Some((code, message)) = no_model_file(&profile) {
        return Ok(empty(incomplete_fit(question, Some(runner_version), running, code, message, None)));
    }
    let mut steps = vec![];
    let mut tell = |tokens: Option<u32>, raw: &Value, takes: Option<bool>| {
        steps.push(json!({
            "context": tokens,
            "answer": fit_code(raw),
            "kv_format": raw["verdict"]["kv_format"],
            "auto_takes": takes,
        }));
    };
    match profile_plan_steps(&binary, &runner_version, env, limits, &profile, cancel, &mut tell) {
        Ok((chosen, raw)) => {
            if let Some(why) = qwen_gate(&raw) {
                return Ok(empty(incomplete_fit(question, Some(runner_version), running, "qwen4_unverified", why.into(), None)));
            }
            if profile.inkling2_cuda()
                && (raw["model"]["architecture"] != "inkling2_loop" || raw["plans"]["device"]["placement"]["backend"] != "cuda")
            {
                return Ok(empty(incomplete_fit(
                    question,
                    Some(runner_version),
                    running,
                    "cuda_unavailable",
                    "Runner did not return an Inkling CUDA plan. Turn CUDA off or check the installed Runner and driver.".into(),
                    None,
                )));
            }
            if profile.qwen4_extended_context()
                && let Some((field, why)) = gates(&profile, &raw).into_iter().next()
            {
                return Err(unavailable(field, why));
            }
            let trained = raw["context"]["trained"].clone();
            if let Some(choice) = &chosen {
                question["context"] = json!(choice.tokens);
                if let Some(kv) = &choice.kv {
                    question["kv"] = json!(kv);
                }
            }
            let mut v = interpret_fit_v1(question, runner_version, running, raw);
            // The desktop labels placement and cache separately. The CLI's
            // fit.check keeps its fits_with_kv answer and the original layer counts.
            if v["answer"] == "fits_with_kv" && v["gpu_layers"].as_u64().zip(v["layers"].as_u64()).is_some_and(|(g, n)| g < n) {
                v["answer"] = json!("partial_gpu");
            }
            if let Some(step) = steps.iter_mut().find(|step| step["auto_takes"] == true) {
                step["answer"] = v["answer"].clone();
                step["kv_format"] = v["kv_format"].clone();
            }
            // Only the profile's model switches belong here. Never copy the process
            // environment or the private local override into a desktop preview.
            let args = profile.serve_arguments("PORT".into(), "PID".into(), chosen.as_ref().map(|c| (c.tokens, c.kv.as_deref())));
            let environment: BTreeMap<_, _> = profile.environment().into_iter().collect();
            v["launch"] = json!({
                "binary": binary.to_string_lossy(),
                "arguments": args.iter().map(|a| a.to_string_lossy()).collect::<Vec<_>>(),
                "environment": environment
            });
            v["chosen"] = json!(chosen);
            // Opt-in capabilities come from the backend's checked model,
            // independent of its file name or which desktop requested it.
            v["cuda_opt_in"] = json!(cfg!(target_os = "linux") && v["fit"]["model"]["architecture"] == "inkling2_loop");
            v["extended_context"] = json!(
                v["fit"]["model"]["architecture"] == "qwen4exp"
                    && v["fit"]["context"]["cap"].as_u64().is_some_and(|cap| Some(cap) < trained.as_u64())
            );
            v["trained_context"] = trained;
            v["steps"] = json!(steps);
            Ok(v)
        }
        Err(NoRunner::Missing(m, rv)) => Ok(empty(incomplete_fit(question, rv, running, m.code, m.message, m.part))),
        Err(NoRunner::Error(e)) => Err(e),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn interpret_fit_distinguishes_host_fits_full_gpu_and_partial_gpu() {
        let raw_host = json!({
            "schema_version": FIT_SCHEMA,
            "model": {"layers": 32},
            "context": {"effective": 8192},
            "machine": {"available_ram_bytes": 16_000_000_000_u64, "gpu": null},
            "verdict": {"code": "fits", "plan": "host", "kv_format": "f16"},
            "plans": {"host": {"code": "fits"}, "device": null},
            "gates": [],
            "notes": [],
        });
        let got_host = interpret_fit_v1(json!({}), "1.25.1".into(), vec![], raw_host);
        assert_eq!((&got_host["answer"], &got_host["gpu_layers"], &got_host["layers"]), (&json!("fits"), &Value::Null, &json!(32)));

        let raw_partial = json!({
            "schema_version": FIT_SCHEMA,
            "model": {"layers": 40},
            "context": {"effective": 32768},
            "machine": {"available_ram_bytes": 32_000_000_000_u64, "gpu": "Card"},
            "verdict": {"code": "fits", "plan": "device", "kv_format": "f16"},
            "plans": {"device": {"placement": {"per_kv_format": {"f16": {"gpu_layers": 22, "layers": 40}}}}},
            "gates": [],
            "notes": [],
        });
        let got_partial = interpret_fit_v1(json!({}), "1.25.1".into(), vec!["i-1".into()], raw_partial);
        assert_eq!(
            (&got_partial["answer"], &got_partial["gpu_layers"], &got_partial["layers"], &got_partial["running"]),
            (&json!("partial_gpu"), &json!(22), &json!(40), &json!(["i-1"]))
        );
    }

    #[test]
    fn what_is_still_to_fetch_is_what_runners_cache_lacks_by_path_and_size() {
        let parts = [("Q4/M-00001-of-00002.gguf".to_string(), 100), ("Q4/M-00002-of-00002.gguf".to_string(), 50)];
        let file = |p: &str, n: u64| json!({"relative_path": p, "size_bytes": n});
        let cached = |repo: &str, files: Value| json!([{"repo": repo, "files": files}]);
        assert_eq!(still_to_fetch("o/m", &parts, &json!([])), Some(150));
        assert_eq!(still_to_fetch("o/m", &parts, &cached("o/m", json!([file("Q4/M-00001-of-00002.gguf", 100)]))), Some(50));
        // A part of another size is one that was cut off, and one of another repository is not this one.
        assert_eq!(still_to_fetch("o/m", &parts, &cached("o/m", json!([file("Q4/M-00001-of-00002.gguf", 99)]))), Some(150));
        assert_eq!(still_to_fetch("o/m", &parts, &cached("o/other", json!([file("Q4/M-00001-of-00002.gguf", 100)]))), Some(150));
        let both = json!([file("Q4/M-00001-of-00002.gguf", 100), file("Q4/M-00002-of-00002.gguf", 50)]);
        assert_eq!(still_to_fetch("o/m", &parts, &cached("o--m", both)), Some(0));
        // Sizes from the Hub whose sum no number holds give no sum, and no wrong one.
        let huge = [("a.gguf".to_string(), u64::MAX / 2 + 1), ("b.gguf".to_string(), u64::MAX / 2 + 1)];
        assert_eq!(still_to_fetch("o/m", &huge, &json!([])), None);
    }

    #[test]
    fn only_a_name_a_question_gives_is_taken_for_its_folder() {
        assert!(ours("fit-0123456789abcdef"));
        for not in [
            "fit-0123456789ABCDEF",
            "fit-0123456789abcde",
            "fit-0123456789abcdef0",
            "fit-mine",
            "fit-",
            "notes.txt",
            "xfit-0123456789abcdef",
        ] {
            assert!(!ours(not), "{not}");
        }
    }

    #[test]
    fn a_fit_names_the_cache_it_estimated_when_the_request_differs() {
        let mut v = json!({"answer":"fits", "context":8192, "kv_format":"f16", "question":{"kv":"q8"}});
        assert!(describe_fit(&v).contains("Runner estimated memory for KV f16. You requested q8."));
        for same in ["auto", "f16"] {
            v["question"]["kv"] = json!(same);
            assert!(!describe_fit(&v).contains("You requested"));
        }
    }

    #[test]
    fn a_header_answer_says_so_with_its_download_and_disk() {
        let v = json!({
            "answer": "fits", "source": "header", "download_bytes": 1000, "disk_short": true, "context": 4096, "kv_format": "f16",
            "question": {"model": "o/m:Q4", "revision": "0123456789abcdef0123"}, "fit": {"gates": [], "notes": []},
        });
        let text = describe_fit(&v);
        assert!(text.starts_with("Fits on this computer\nestimated from the model's header, before a download\n"), "{text}");
        assert!(
            text.contains(
                "model: o/m:Q4 at 0123456789abcdef0123\nto fetch it: pull o/m:Q4 --revision 0123456789abcdef0123\ndownload: 1000 bytes\ndisk: too little free space"
            ),
            "{text}"
        );
    }

    #[test]
    fn only_confirmed_memory_shortfalls_block_automatic_resume() {
        for blocked in [
            json!({"answer": "does_not_fit"}),
            json!({"answer": "pages"}),
            json!({"answer": "will_not_load", "fit": {"refusal": {"code": "no_memory", "message": "out of memory"}}}),
            json!({"answer": "will_not_load", "fit": {"refusal": {"code": "mtp_partial_split", "message": "MTP needs full offload"}}}),
        ] {
            assert!(confirmed_insufficient_memory(&blocked).is_some(), "{blocked}");
        }
        for allowed in [
            json!({"answer": "fits"}),
            json!({"answer": "partial_gpu"}),
            json!({"answer": "fits_with_kv"}),
            json!({"answer": "unknown"}),
            json!({"answer": "incomplete"}),
            json!({"answer": "will_not_load", "fit": {"refusal": {"code": "unreadable", "message": "bad header"}}}),
        ] {
            assert!(confirmed_insufficient_memory(&allowed).is_none(), "{allowed}");
        }
    }
}
