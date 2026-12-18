//! Offline cache inventory (`runner cached --json`) and local-profile fit checks
//! (`runner --info fit --format json`), run as bounded subprocesses without holding the supervisor lock.
use crate::contract::{ApiError, Code, now};
use crate::limits::Limits;
use crate::process;
use crate::profile::{Profile, plain_name};
use crate::setup::{self, Env, Paths};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::ffi::OsStr;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::process::Command;

pub const CACHED_SCHEMA: &str = "xyntetik.runner.cached.v1";
pub const FIT_SCHEMA: &str = "xyntetik.runner.fit.v1";

fn normalized_path(p: &Path) -> PathBuf {
    p.canonicalize().unwrap_or_else(|_| p.to_path_buf())
}

fn free_disk_bytes(cache_root: Option<&str>) -> Option<u64> {
    let root = Path::new(cache_root?);
    let target = root.ancestors().find(|p| !p.as_os_str().is_empty() && p.exists())?;
    let vfs = nix::sys::statvfs::statvfs(target).ok()?;
    #[allow(clippy::unnecessary_cast)]
    Some((vfs.blocks_available() as u64).saturating_mul(vfs.fragment_size() as u64))
}

fn profile_model_usage(profiles_dir: &Path) -> BTreeMap<PathBuf, Vec<String>> {
    let mut map: BTreeMap<PathBuf, Vec<String>> = BTreeMap::new();
    let Ok(meta) = profiles_dir.symlink_metadata() else { return map };
    if !meta.is_dir() || meta.uid() != nix::unistd::geteuid().as_raw() {
        return map;
    }
    let Ok(entries) = std::fs::read_dir(profiles_dir) else { return map };
    for entry in entries.flatten() {
        let file = entry.file_name();
        let Some(id) = file.to_str().and_then(|s| s.strip_suffix(".json")).filter(|s| plain_name(s)) else { continue };
        if let Ok(p) = Profile::load(profiles_dir, id) {
            map.entry(normalized_path(p.model_path())).or_default().push(p.profile_id);
        }
    }
    for ids in map.values_mut() {
        ids.sort();
        ids.dedup();
    }
    map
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

    let usage = profile_model_usage(&paths.profiles());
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
    let verdict_code = raw["verdict"]["code"].as_str().unwrap_or("unknown");
    let plan = raw["verdict"]["plan"].as_str();
    let kv_format = raw["verdict"]["kv_format"].as_str();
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
    let gpu = raw["machine"]["gpu"].as_str();
    let context = raw["context"]["effective"].as_i64();
    let checked_at = now();
    let estimated_bars = crate::telemetry::estimated_bars_from_fit(&checked_at, &raw);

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

/// Ask the selected Runner whether `profile` fits on this computer in its start environment.
pub fn check_profile(paths: &Paths, env: &Env, limits: &Limits, profile: &Profile, running: Vec<String>) -> Result<Value, ApiError> {
    let question = profile.fit_question();
    if let Err(e) = process::cpu_runs_runner() {
        return Ok(incomplete_fit(question, None, running, "no_runner", e.message, None));
    }
    let binary = match setup::select_binary(paths, env.get(OsStr::new("PATH")).map(|p| p.as_os_str())) {
        Ok(b) => b,
        Err(e) => return Ok(incomplete_fit(question, None, running, "no_runner", e.message, None)),
    };
    let runner_version = match setup::check_version(&binary, profile.min_runner.as_deref(), env, limits.version_timeout) {
        Ok(v) => v,
        Err(e) if e.code == Code::BinaryTooOld => {
            let rv = e.details.get("runner_version").and_then(Value::as_str).map(str::to_owned);
            return Ok(incomplete_fit(question, rv, running, "runner_too_old", e.message, None));
        }
        Err(e) if matches!(e.code, Code::NoBinary | Code::CpuUnsupported) => {
            return Ok(incomplete_fit(question, None, running, "no_runner", e.message, None));
        }
        Err(e) => return Err(e),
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

    let mut cmd = Command::new(&binary);
    cmd.args(profile.fit_arguments()).env_clear().envs(env).current_dir("/");
    let (ended, out) = process::output_within(cmd, limits.fit_timeout)
        .map_err(|e| ApiError::new(Code::Internal, e).with("runner_version", runner_version.as_str()))?;
    if ended.illegal_instruction() {
        return Err(ApiError::new(Code::CpuUnsupported, "Runner stopped on an instruction this processor does not have"));
    }
    if ended.signal.is_some() {
        return Err(ApiError::new(Code::Internal, format!("Runner {runner_version} fit ended with {ended}"))
            .with("runner_version", runner_version.as_str()));
    }
    let raw: Value = serde_json::from_slice(&out).map_err(|_| {
        ApiError::new(Code::Internal, format!("Runner {runner_version} wrote no readable fit JSON object ({ended})"))
            .with("runner_version", runner_version.as_str())
    })?;
    if !raw.is_object() {
        return Err(ApiError::new(Code::Internal, format!("Runner {runner_version} wrote a non-object fit report"))
            .with("runner_version", runner_version.as_str()));
    }
    if raw.get("schema_version").and_then(Value::as_str) != Some(FIT_SCHEMA) {
        let shown = raw.get("schema_version").and_then(Value::as_str).unwrap_or("none");
        let msg = format!("Runner {runner_version} returned fit schema {shown}, expected {FIT_SCHEMA}");
        return Ok(incomplete_fit(question, Some(runner_version), running, "unsupported_schema", msg, None));
    }

    Ok(interpret_fit_v1(question, runner_version, running, raw))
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
    if let Some(ctx) = v["context"].as_i64() {
        let kv = v["kv_format"].as_str().unwrap_or("-");
        out += &format!("context: {ctx}, kv: {kv}\n");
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
