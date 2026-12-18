//! Cached model inventory (`inventory.list` / `models`) and local-profile fit (`fit.check` / `fit --profile`),
//! tested offline with scripted Runner stand-ins.
mod common;
use common::*;
use dojo_runner::client::Client;
use dojo_runner::server;
use dojo_runner::supervisor::{Outside, Supervisor};
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;
use std::time::{Duration, Instant};

fn install_script(h: &Home, version: &str, body: &str) {
    let dir = h.paths.versions().join(version);
    std::fs::create_dir_all(&dir).unwrap();
    let bin = dir.join("runner");
    std::fs::write(&bin, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    h.made(&bin);
}

struct ServerGuard(Arc<Supervisor>);

impl Drop for ServerGuard {
    fn drop(&mut self) {
        let _ = self.0.shutdown(true);
        self.0.end();
    }
}

fn serve_in_background(h: &Home, outside: Outside) -> (Arc<Supervisor>, ServerGuard, Client) {
    guard::clear(h.dir.path());
    let only = server::only_one(&h.paths).unwrap().expect("free lock");
    let sup = Supervisor::new(h.paths.clone(), DOJO_RUNNER.into(), h.limits.clone(), outside);
    let bg = sup.clone();
    let paths = h.paths.clone();
    std::thread::spawn(move || {
        let _ = server::serve(bg, &paths, only);
    });
    until("socket answers", Duration::from_secs(5), || Client::find(&h.paths).ok().flatten().is_some());
    let client = Client::find(&h.paths).unwrap().unwrap();
    let guard = ServerGuard(sup.clone());
    (sup, guard, client)
}

fn recorded_fit(verdict: Value, model_layers: Option<i64>, gpu: Option<&str>, device_plan: Value, refusal: Value) -> Value {
    json!({
        "schema_version": "xyntetik.runner.fit.v1",
        "runner_version": "1.25.2",
        "path": "/models/test.gguf",
        "model": model_layers.map(|layers| json!({
            "architecture": "qwen3",
            "layers": layers,
            "experts": null,
            "experts_used": null,
            "sparse": false,
            "nextn_blocks_declared": 0,
            "nextn_blocks_charged": false,
            "split_parts": 1
        })).unwrap_or(Value::Null),
        "context": if model_layers.is_some() {
            json!({"requested": 16384, "effective": 16384, "trained": 32768, "cap": null})
        } else {
            Value::Null
        },
        "estimate": if model_layers.is_some() {
            json!({
                "weights_bytes": 8_589_934_592_u64,
                "hot_set_bytes": 8_589_934_592_u64,
                "cpu_matvec_scratch_bytes": 16_777_216_u64,
                "row_gathered_bytes": null,
                "slots": 2,
                "kv_flat_bytes": {"f16": 2_147_483_648_u64, "q8": 1_073_741_824_u64, "k8v4": 805_306_368_u64, "fp4": 536_870_912_u64}
            })
        } else {
            Value::Null
        },
        "machine": {
            "available_ram_bytes": if verdict["code"] == json!("unknown") { Value::Null } else { json!(34_359_738_368_u64) },
            "gpu": gpu
        },
        "verdict": verdict,
        "plans": if model_layers.is_some() {
            json!({
                "host": {
                    "code": "fits",
                    "kv_format": "f16",
                    "required_host_bytes": 10_754_195_456_u64,
                    "available_host_bytes": 34_359_738_368_u64,
                    "spare_host_bytes": 23_605_542_912_i64
                },
                "device": device_plan
            })
        } else {
            Value::Null
        },
        "refusal": refusal,
        "gates": [{"code": "qwen4_unverified", "switch": "RUNNER_ALLOW_UNVERIFIED_QWEN4=1", "context_cap": 33215, "message": "gated"}],
        "notes": [{"code": "kv_ring_possible", "message": "KV is the flat cache"}],
        "detail": null
    })
}

fn device_plan_with(layers: i64, f16_gpu: i64, q8_gpu: i64, code: &str, kv: &str) -> Value {
    json!({
        "code": code,
        "kv_format": kv,
        "required_host_bytes": 4_294_967_296_u64,
        "available_host_bytes": 34_359_738_368_u64,
        "spare_host_bytes": 30_064_771_072_i64,
        "placement": {
            "backend": "cuda",
            "device": "Test GPU 16GB",
            "budget_bytes": 15_032_385_536_u64,
            "scratch_and_headroom_bytes": 1_073_741_824_u64,
            "headroom_bytes": 536_870_912_u64,
            "per_kv_format": {
                "f16": {"gpu_layers": f16_gpu, "layers": layers, "kv_ring": false, "host_bytes": 4_294_967_296_u64, "device_bytes": 12_000_000_000_u64, "device_weight_bytes": 10_000_000_000_u64},
                "q8": {"gpu_layers": q8_gpu, "layers": layers, "kv_ring": false, "host_bytes": 2_147_483_648_u64, "device_bytes": 14_000_000_000_u64, "device_weight_bytes": 12_000_000_000_u64},
                "k8v4": null,
                "fp4": null
            },
            "full_offload_kv_format": if f16_gpu < layers && q8_gpu == layers { json!("q8") } else { Value::Null },
            "experts_on_host": null
        }
    })
}

#[test]
fn inventory_lists_cached_models_attaches_used_by_keeps_exit_one_entries_and_checks_schema() {
    let h = Home::new();
    let cache_dir = h.dir.path().join("hf-cache");
    let repo_dir = cache_dir.join("org--coder");
    std::fs::create_dir_all(&repo_dir).unwrap();
    let cached_a = repo_dir.join("coder-q8.gguf");
    let cached_b = repo_dir.join("coder-q4.gguf");
    std::fs::write(&cached_a, "gguf-a").unwrap();
    std::fs::write(&cached_b, "gguf-b").unwrap();
    h.made(&cached_a);
    h.made(&cached_b);

    // Two profiles reference `cached_a`; none references `cached_b`.
    h.profile_for("alpha", &cached_a, json!({}));
    h.profile_for("zeta", &cached_a, json!({}));

    let seen_args = h.dir.path().join("cached.args");
    let seen_env = h.dir.path().join("cached.env");
    let payload_file = h.dir.path().join("cached.json");
    let exit_file = h.dir.path().join("cached.rc");
    for f in [&seen_args, &seen_env, &payload_file, &exit_file] {
        std::fs::write(f, "").unwrap();
        h.made(f);
    }
    std::fs::write(&exit_file, "0").unwrap();

    install_script(
        &h,
        "1.25.2",
        &format!(
            r#"if [ "$1" = "--version" ]; then echo "runner 1.25.2"; exit 0; fi
printf '%s\n' "$@" > "{}"
printf 'CACHE=%s\nSECRET=%s\n' "${{RUNNER_HF_CACHE:-}}" "${{UNLISTED_SECRET:-}}" > "{}"
cat "{}"
exit $(cat "{}")"#,
            seen_args.display(),
            seen_env.display(),
            payload_file.display(),
            exit_file.display()
        ),
    );

    let write_cached_doc = |schema: &str, sha: Option<&str>, status: &str, errors: Value| {
        let doc = json!({
            "schema_version": schema,
            "cache_root": cache_dir,
            "models": [
                {
                    "path": cached_a,
                    "repo": "org/coder",
                    "cache_dir": "org--coder",
                    "size_bytes": 4_294_967_296_u64,
                    "complete": true,
                    "auxiliary": false,
                    "parts_expected": 1,
                    "files": [{
                        "path": cached_a,
                        "relative_path": "coder-q8.gguf",
                        "size_bytes": 4_294_967_296_u64,
                        "sha256": sha,
                        "hash_status": status,
                        "listed_sha256": sha,
                        "listed_size_bytes": 4_294_967_296_u64,
                        "listing_match": sha.map(|_| true)
                    }]
                },
                {
                    "path": cached_b,
                    "repo": null,
                    "cache_dir": "org--coder",
                    "size_bytes": 2_147_483_648_u64,
                    "complete": false,
                    "auxiliary": false,
                    "parts_expected": 2,
                    "files": [{
                        "path": cached_b,
                        "relative_path": "coder-q4.gguf",
                        "size_bytes": 2_147_483_648_u64,
                        "sha256": null,
                        "hash_status": status,
                        "listed_sha256": null,
                        "listed_size_bytes": null,
                        "listing_match": null
                    }]
                }
            ],
            "errors": errors
        });
        std::fs::write(&payload_file, doc.to_string()).unwrap();
    };

    let mut outside = h.outside();
    outside.around.insert("RUNNER_HF_CACHE".into(), cache_dir.clone().into_os_string());
    outside.around.insert("UNLISTED_SECRET".into(), "must-not-pass".into());
    let (sup, _guard, mut client) = serve_in_background(&h, outside);

    // 1. Default `inventory.list` uses `--sizes-only` on the selected (newest 1.25.2) Runner in the start env.
    write_cached_doc("xyntetik.runner.cached.v1", None, "not_requested", json!([]));
    let res = client.ask("inventory.list", json!({})).unwrap().expect("inventory.list ok");
    assert_eq!(std::fs::read_to_string(&seen_args).unwrap().lines().collect::<Vec<_>>(), ["cached", "--json", "--sizes-only"]);
    let env_text = std::fs::read_to_string(&seen_env).unwrap();
    assert!(env_text.contains(&format!("CACHE={}", cache_dir.display())), "{env_text}");
    assert!(env_text.contains("SECRET=\n"), "unlisted env stripped: {env_text}");
    assert_eq!(res["runner_version"], json!("1.25.2"));
    assert_eq!(res["cache_root"], json!(cache_dir));
    assert!(res["free_disk_bytes"].as_u64().is_some_and(|n| n > 0), "{res}");
    assert_eq!(res["models"][0]["used_by"], json!(["alpha", "zeta"]));
    assert_eq!(res["models"][1]["used_by"], json!([]));
    assert_eq!(res["errors"], json!([]));

    // 2. `--digests` omits `--sizes-only`, and exit code 1 with entries + errors keeps both and prints errors first on CLI.
    let digest = "a".repeat(64);
    write_cached_doc(
        "xyntetik.runner.cached.v1",
        Some(&digest),
        "computed",
        json!([{"path": cache_dir.join("broken--repo"), "error": "cannot read directory"}]),
    );
    std::fs::write(&exit_file, "1").unwrap();

    let cli_out = guard::command(h.dir.path(), DOJO_RUNNER).args(["models", "--digests", "--json"]).output().unwrap();
    assert_eq!(cli_out.status.code(), Some(0), "{cli_out:?}");
    let cli_json: Value = serde_json::from_slice(&cli_out.stdout).unwrap();
    assert_eq!(std::fs::read_to_string(&seen_args).unwrap().lines().collect::<Vec<_>>(), ["cached", "--json"]);
    assert_eq!(cli_json["ok"], json!(true));
    assert_eq!(cli_json["result"]["models"][0]["files"][0]["sha256"], json!(digest));
    assert_eq!(cli_json["result"]["errors"][0]["error"], json!("cannot read directory"));

    let human = String::from_utf8(guard::command(h.dir.path(), DOJO_RUNNER).args(["models"]).output().unwrap().stdout).unwrap();
    let err_pos = human.find("cannot read directory").expect("error shown in human output");
    let entry_pos = human.find("coder-q8.gguf").expect("entry shown in human output");
    assert!(err_pos < entry_pos, "errors must appear above entries: {human}");

    // 3. Unsupported schema is rejected naming the Runner version.
    write_cached_doc("xyntetik.runner.cached.v2", None, "not_requested", json!([]));
    std::fs::write(&exit_file, "0").unwrap();
    let bad_schema = client.ask("inventory.list", json!({"digests": false})).unwrap().unwrap_err();
    assert_eq!(bad_schema.code.word(), "unsupported_schema");
    assert!(bad_schema.message.contains("1.25.2"), "{bad_schema}");

    sup.shutdown(true).unwrap();
    sup.end();
}

#[test]
fn a_fit_timeout_reports_the_limit_and_reaps_the_stalled_runner() {
    let mut h = Home::new();
    h.limits.fit_timeout = Duration::from_millis(1500);
    h.profile("stalled", json!({}), json!({}));
    let pid_path = h.dir.path().join("stalled.pid");
    install_script(
        &h,
        "1.25.2",
        &format!(
            r#"if [ "$1" = "--version" ]; then echo "runner 1.25.2"; exit 0; fi
echo $$ > "{}"
exec sleep 30"#,
            pid_path.display(),
        ),
    );
    let (sup, _guard, mut client) = serve_in_background(&h, h.outside());
    client.ask("version.select", json!({"version": "1.25.2"})).unwrap().unwrap();
    let error = client.ask("fit.check", json!({"profile_id": "stalled"})).unwrap().unwrap_err();
    let pid = std::fs::read_to_string(&pid_path).unwrap().trim().parse::<u32>().unwrap();
    assert!(!alive(pid), "the timed out Runner is still alive");
    assert!(error.message.contains("did not answer within 1.5 s"), "wrong time limit");
    sup.shutdown(true).unwrap();
    sup.end();
}

#[test]
fn fit_check_reuses_selected_runner_and_launch_settings_maps_all_verdicts_and_reports_incomplete_honestly() {
    let h = Home::new();

    // Keep a serving instance on `1.25.1` (`fake-runner`) so `running` is populated during fit checks!
    h.profile("live", json!({}), json!({}));

    let model = h.dir.path().join("target.gguf");
    std::fs::write(&model, "gguf-header").unwrap();
    h.made(&model);

    // Profile uses fixed context, kv auto (which must NOT pass `--kv auto` to Runner), slots 2, idle_unload_s=None,
    // and another single-slot profile with idle_unload_s=300 (which must NOT pass `--ttl` to `--info fit`).
    h.profile_for(
        "coding",
        &model,
        json!({
            "context": {"mode": "fixed", "tokens": 16384},
            "kv": "auto",
            "slots": 2,
            "gpu": {"mode": "layers", "layers": 28}
        }),
    );
    h.profile_for(
        "ttl_prof",
        &model,
        json!({
            "context": {"mode": "fixed", "tokens": 8192},
            "kv": "q8",
            "slots": 1,
            "idle_unload_s": 300,
            "gpu": {"mode": "auto"}
        }),
    );

    let seen_args = h.dir.path().join("fit.args");
    let seen_env = h.dir.path().join("fit.env");
    let fit_payload = h.dir.path().join("fit.json");
    let fit_rc = h.dir.path().join("fit.rc");
    let hold = h.dir.path().join("fit.hold");
    for f in [&seen_args, &seen_env, &fit_payload, &fit_rc, &hold] {
        std::fs::write(f, "").unwrap();
        h.made(f);
    }
    std::fs::write(&fit_rc, "0").unwrap();

    install_script(
        &h,
        "1.24.0",
        r#"if [ "$1" = "--version" ]; then echo "runner 1.24.0"; exit 0; fi
exit 1"#,
    );
    install_script(
        &h,
        "1.25.2",
        &format!(
            r#"if [ "$1" = "--version" ]; then echo "runner 1.25.2 (t3)"; exit 0; fi
for a in "$@"; do
  if [ "$a" = "--ttl" ] || [ "$a" = "auto" -a "$prev" = "--kv" ]; then
    echo "error: invalid fit flag $prev $a" >&2
    exit 1
  fi
  prev="$a"
done
printf '%s\n' "$@" > "{}"
printf 'CUDA=%s\nSECRET=%s\n' "${{CUDA_VISIBLE_DEVICES:-}}" "${{UNLISTED_SECRET:-}}" > "{}"
hold="{}"
if [ -s "$hold" ]; then
  echo waiting > "$hold"
  while [ -s "$hold" ]; do sleep 0.02; done
fi
cat "{}"
exit $(cat "{}")"#,
            seen_args.display(),
            seen_env.display(),
            hold.display(),
            fit_payload.display(),
            fit_rc.display()
        ),
    );

    let mut outside = h.outside();
    outside.around.insert("CUDA_VISIBLE_DEVICES".into(), "0".into());
    outside.around.insert("UNLISTED_SECRET".into(), "do-not-leak".into());
    let (sup, _guard, mut client) = serve_in_background(&h, outside);

    // Start `live` using selected `1.25.1` (`fake-runner`) first, then select `1.25.2` for fit probes.
    client.ask("version.select", json!({"version": "1.25.1"})).unwrap().unwrap();
    let live = serving(&sup, "live");
    client.ask("version.select", json!({"version": "1.25.2"})).unwrap().unwrap();

    // Verify exact flags for `coding` (`kv: "auto"` omitted, `--parallel 2`, `--gpu 28`) and `ttl_prof` (`--ttl` omitted, `--kv q8`, `--gpu auto`).
    let full_gpu = recorded_fit(
        json!({"code": "fits", "plan": "device", "kv_format": "f16", "spare_bytes": 30_064_771_072_i64}),
        Some(40),
        Some("Test GPU 16GB"),
        device_plan_with(40, 40, 40, "fits", "f16"),
        Value::Null,
    );
    std::fs::write(&fit_payload, full_gpu.to_string()).unwrap();

    let r_coding = client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().expect("fit.check coding");
    assert_eq!(
        std::fs::read_to_string(&seen_args).unwrap().lines().collect::<Vec<_>>(),
        ["--info", "fit", "--format", "json", "-m", model.to_str().unwrap(), "-c", "16384", "--parallel", "2", "--gpu", "28"]
    );
    let env_seen = std::fs::read_to_string(&seen_env).unwrap();
    assert!(env_seen.contains("CUDA=0\n") && env_seen.contains("SECRET=\n"), "{env_seen}");
    assert_eq!(r_coding["answer"], json!("fits"));
    assert_eq!(r_coding["runner_version"], json!("1.25.2"));
    assert_eq!(r_coding["source"], json!("local_file"));
    assert_eq!(r_coding["header_bytes"], Value::Null);
    assert_eq!(r_coding["download_bytes"], Value::Null);
    assert_eq!(r_coding["disk_short"], Value::Null);
    assert_eq!(r_coding["gpu"], json!("Test GPU 16GB"));
    assert_eq!(r_coding["gpu_layers"], json!(40));
    assert_eq!(r_coding["layers"], json!(40));
    assert_eq!(r_coding["context"], json!(16384));
    assert_eq!(r_coding["kv_format"], json!("f16"));
    assert_eq!(r_coding["running"], json!([live.instance_id]));
    assert_eq!(r_coding["missing"], json!([]));
    assert_eq!(r_coding["fit"], full_gpu, "Runner fit object must be preserved unchanged");

    let r_ttl = client.ask("fit.check", json!({"profile_id": "ttl_prof"})).unwrap().expect("fit.check ttl_prof");
    assert_eq!(
        std::fs::read_to_string(&seen_args).unwrap().lines().collect::<Vec<_>>(),
        ["--info", "fit", "--format", "json", "-m", model.to_str().unwrap(), "-c", "8192", "--kv", "q8", "--gpu", "auto"]
    );
    assert_eq!(r_ttl["answer"], json!("fits"));

    // Check every verdict mapping from D82.5.4 section 3.4 + unknown raw word + exit 1 with JSON object!
    let cases = [
        // Host-only `fits` -> `fits` (NOT `partial_gpu`), `gpu_layers: null`.
        (
            recorded_fit(
                json!({"code": "fits", "plan": "host", "kv_format": "f16", "spare_bytes": 100}),
                Some(32),
                None,
                Value::Null,
                Value::Null,
            ),
            0,
            "fits",
            Value::Null,
            json!(32),
        ),
        // Device `fits` with 22 of 40 layers on GPU -> `partial_gpu`.
        (
            recorded_fit(
                json!({"code": "fits", "plan": "device", "kv_format": "f16", "spare_bytes": 100}),
                Some(40),
                Some("Test GPU 16GB"),
                device_plan_with(40, 22, 40, "fits", "f16"),
                Value::Null,
            ),
            0,
            "partial_gpu",
            json!(22),
            json!(40),
        ),
        // `fits_with_kv` (`q8`) -> `fits_with_kv` with `q8`'s `gpu_layers`.
        (
            recorded_fit(
                json!({"code": "fits_with_kv", "plan": "device", "kv_format": "q8", "spare_bytes": 100}),
                Some(40),
                Some("Test GPU 16GB"),
                device_plan_with(40, 22, 36, "fits_with_kv", "q8"),
                Value::Null,
            ),
            0,
            "fits_with_kv",
            json!(36),
            json!(40),
        ),
        // `pages` -> `pages`.
        (
            recorded_fit(
                json!({"code": "pages", "plan": "host", "kv_format": "fp4", "spare_bytes": -4_000_000_000_i64}),
                Some(40),
                None,
                Value::Null,
                Value::Null,
            ),
            0,
            "pages",
            Value::Null,
            json!(40),
        ),
        // `does_not_fit` with exit code 1 (as `inkling2_loop` emits) -> object still counts!
        (
            recorded_fit(
                json!({"code": "does_not_fit", "plan": "host", "kv_format": "f32", "spare_bytes": -8_000_000_000_i64}),
                Some(28),
                None,
                Value::Null,
                Value::Null,
            ),
            1,
            "does_not_fit",
            Value::Null,
            json!(28),
        ),
        // `will_not_load` with exit code 1 and header refusal -> object counts!
        (
            recorded_fit(
                json!({"code": "will_not_load", "plan": null, "kv_format": null, "spare_bytes": null}),
                None,
                None,
                Value::Null,
                json!({"code": "missing_part", "message": "part 2 of 3 cannot be read", "part": 2, "part_count": 3}),
            ),
            1,
            "will_not_load",
            Value::Null,
            Value::Null,
        ),
        // `unknown` -> `unknown`.
        (
            recorded_fit(
                json!({"code": "unknown", "plan": "host", "kv_format": null, "spare_bytes": null}),
                Some(40),
                None,
                Value::Null,
                Value::Null,
            ),
            0,
            "unknown",
            Value::Null,
            json!(40),
        ),
        // Unknown future `verdict.code` -> preserved as raw word!
        (
            recorded_fit(
                json!({"code": "future_tier", "plan": "host", "kv_format": "q8", "spare_bytes": 0}),
                Some(16),
                None,
                Value::Null,
                Value::Null,
            ),
            0,
            "future_tier",
            Value::Null,
            json!(16),
        ),
    ];

    for (obj, rc, want_answer, want_gpu_layers, want_layers) in cases {
        std::fs::write(&fit_payload, obj.to_string()).unwrap();
        std::fs::write(&fit_rc, rc.to_string()).unwrap();
        let got = client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().unwrap();
        assert_eq!(got["answer"], json!(want_answer), "{want_answer}: {got}");
        assert_eq!(got["gpu_layers"], want_gpu_layers, "{want_answer}");
        assert_eq!(got["layers"], want_layers, "{want_answer}");
        assert_eq!(got["fit"], obj, "{want_answer}");
    }
    std::fs::write(&fit_rc, "0").unwrap();

    // CLI `dojo-runner fit --profile coding` works in both JSON and human output modes.
    std::fs::write(&fit_payload, full_gpu.to_string()).unwrap();
    let cli_json_out = guard::command(h.dir.path(), DOJO_RUNNER).args(["fit", "--profile", "coding", "--json"]).output().unwrap();
    assert_eq!(cli_json_out.status.code(), Some(0));
    let parsed: Value = serde_json::from_slice(&cli_json_out.stdout).unwrap();
    assert_eq!(parsed["result"]["answer"], json!("fits"));
    let cli_human =
        String::from_utf8(guard::command(h.dir.path(), DOJO_RUNNER).args(["fit", "--profile", "coding"]).output().unwrap().stdout).unwrap();
    assert!(cli_human.contains("Fits on this computer"), "{cli_human}");

    // Keep the fit blocked until a concurrent status request has returned.
    // Normal probes get the production deadline even on a loaded builder.
    std::fs::write(&hold, "hold").unwrap();
    let paths_bg = h.paths.clone();
    let slow_fit = std::thread::spawn(move || {
        let mut c2 = Client::find(&paths_bg).unwrap().unwrap();
        c2.ask("fit.check", json!({"profile_id": "coding"})).unwrap()
    });
    until("fit command reached its barrier", Duration::from_secs(5), || {
        std::fs::read_to_string(&hold).is_ok_and(|s| s.trim() == "waiting")
    });
    let st = client.ask("status", json!({})).unwrap().unwrap();
    assert!(st["supervisor"]["pid"].is_u64());
    assert!(!slow_fit.is_finished());
    std::fs::write(&hold, "").unwrap();
    assert_eq!(slow_fit.join().unwrap().unwrap()["answer"], json!("fits"));

    // Missing or unreadable JSON object on stdout is an error, never a guessed verdict.
    std::fs::write(&fit_payload, "not json").unwrap();
    std::fs::write(&fit_rc, "1").unwrap();
    assert!(client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().is_err());

    // Unsupported schema -> `answer: "incomplete"`, `missing[0].code == "unsupported_schema"` with `runner_version`.
    let mut v2 = full_gpu.clone();
    v2["schema_version"] = json!("xyntetik.runner.fit.v2");
    std::fs::write(&fit_payload, v2.to_string()).unwrap();
    std::fs::write(&fit_rc, "0").unwrap();
    let inc_schema = client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().unwrap();
    assert_eq!(inc_schema["answer"], json!("incomplete"));
    assert_eq!(inc_schema["runner_version"], json!("1.25.2"));
    assert_eq!(inc_schema["missing"][0]["code"], json!("unsupported_schema"));
    assert_eq!(inc_schema["fit"], Value::Null);

    // Missing model file -> `answer: "incomplete"`, `missing[0].code == "not_found"`.
    h.profile_for("gone_model", &h.dir.path().join("absent.gguf"), json!({}));
    let inc_missing = client.ask("fit.check", json!({"profile_id": "gone_model"})).unwrap().unwrap();
    assert_eq!(inc_missing["answer"], json!("incomplete"));
    assert_eq!(inc_missing["missing"][0]["code"], json!("not_found"));
    assert_eq!(inc_missing["fit"], Value::Null);

    // Runner too old (`1.24.0`) -> `answer: "incomplete"`, `missing[0].code == "runner_too_old"`, `runner_version: "1.24.0"`.
    // Note `version.select` refuses selecting `< 1.25.0`, so write `selected` directly to simulate an older selected/PATH binary.
    std::fs::write(h.paths.selected(), "1.24.0").unwrap();
    let inc_old = client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().unwrap();
    assert_eq!(inc_old["answer"], json!("incomplete"));
    assert_eq!(inc_old["runner_version"], json!("1.24.0"));
    assert_eq!(inc_old["missing"][0]["code"], json!("runner_too_old"));
    assert_eq!(inc_old["fit"], Value::Null);

    // No Runner binary -> `answer: "incomplete"`, `missing[0].code == "no_runner"`.
    std::fs::write(h.paths.selected(), "path").unwrap();
    let inc_none = client.ask("fit.check", json!({"profile_id": "coding"})).unwrap().unwrap();
    assert_eq!(inc_none["answer"], json!("incomplete"));
    assert_eq!(inc_none["runner_version"], Value::Null);
    assert_eq!(inc_none["missing"][0]["code"], json!("no_runner"));

    // Unknown profile -> `Code::NotFound`.
    std::fs::write(h.paths.selected(), "1.25.1").unwrap();
    assert_eq!(client.ask("fit.check", json!({"profile_id": "no_such_profile"})).unwrap().unwrap_err().code.word(), "not_found");

    sup.shutdown(true).unwrap();
    sup.end();
}

#[test]
fn pre_resume_fit_refuses_confirmed_insufficient_memory_keeps_pause_supports_force_and_preserves_compatibility() {
    let mut h = Home::new();
    h.limits.yield_quiet_interval = Duration::from_millis(80);
    h.limits.health_poll_starting = Duration::from_millis(40);
    h.limits.health_poll_serving = Duration::from_millis(80);
    h.limits.release_measure_poll = Duration::from_millis(40);
    h.limits.release_measure_limit = Duration::from_millis(200);

    // `fail` in `fake-runner` triggers only when `--serve` actually runs. While refused before launch, no process starts.
    let model = h.profile("m", json!({}), json!({"context": {"mode": "fixed", "tokens": 16384}}));
    let (sup, _guard, mut client) = serve_in_background(&h, h.outside());

    let started = serving(&sup, "m");
    let saved_port = started.port.unwrap();
    done(&sup, &sup.pause("m", true).unwrap());
    assert_eq!(instance(&sup, "m").pause.as_ref().and_then(|p| p.port), Some(saved_port));

    let set_how = |how: Value| {
        std::fs::write(&model, how.to_string()).unwrap();
    };
    let run_cli = |args: &[&str]| {
        let mut all = args.to_vec();
        all.push("--json");
        let o = guard::command(h.dir.path(), DOJO_RUNNER).args(&all).output().unwrap();
        let v: Value = serde_json::from_slice(&o.stdout).unwrap_or_else(|e| panic!("{args:?}: {e}: {o:?}"));
        (o.status.code().unwrap(), v)
    };

    // 1. Confirmed insufficient memory (`pages`) is refused before launch and keeps `pause` + `saved_port` intact.
    let pages_fit = recorded_fit(
        json!({"code": "pages", "plan": "host", "kv_format": "fp4", "spare_bytes": -6_000_000_000_i64}),
        Some(40),
        None,
        Value::Null,
        Value::Null,
    );
    set_how(json!({"fit": pages_fit, "fail": "error: should never have launched"}));
    let err_pages = client.ask("instance.resume", json!({"instance_id": "m"})).unwrap().expect_err("pages must refuse automatic resume");
    assert_eq!(err_pages.code.word(), "does_not_fit");
    assert_eq!(err_pages.details.get("answer"), Some(&json!("pages")));
    assert!(err_pages.message.contains("--force"), "{err_pages}");
    let after_pages = instance(&sup, "m");
    assert_eq!((after_pages.state.answers(), after_pages.pid, after_pages.failure), (false, None, None));
    assert_eq!(after_pages.pause.as_ref().and_then(|p| p.port), Some(saved_port));

    // 2. Confirmed insufficient memory (`does_not_fit` with exit code 1, as `inkling2_loop` emits) is refused on CLI too.
    let dnf_fit = recorded_fit(
        json!({"code": "does_not_fit", "plan": "host", "kv_format": "f32", "spare_bytes": -8_000_000_000_i64}),
        Some(28),
        None,
        Value::Null,
        Value::Null,
    );
    set_how(json!({"fit": dnf_fit, "fit_exit": 1, "fail": "error: should never have launched"}));
    let (rc, cli_dnf) = run_cli(&["resume", "m"]);
    assert_eq!(rc, 1, "{cli_dnf}");
    assert_eq!(cli_dnf["error"]["code"], json!("does_not_fit"));
    assert_eq!(cli_dnf["error"]["details"]["answer"], json!("does_not_fit"));
    assert_eq!(instance(&sup, "m").pause.as_ref().and_then(|p| p.port), Some(saved_port));
    let on_disk: Value = serde_json::from_str(&std::fs::read_to_string(h.paths.managed()).unwrap()).unwrap();
    assert_eq!(on_disk["instances"][0]["pause"]["port"], json!(saved_port));

    // 3. `will_not_load` due to `mtp_partial_split` (VRAM too full for CUDA MTP full offload) is also refused before launch.
    let mtp_fit = recorded_fit(
        json!({"code": "will_not_load", "plan": "device", "kv_format": "f16", "spare_bytes": null}),
        Some(40),
        Some("Test GPU 16GB"),
        device_plan_with(40, 20, 24, "will_not_load", "f16"),
        json!({"code": "mtp_partial_split", "message": "MTP on CUDA requires full offload", "part": null, "part_count": null}),
    );
    set_how(json!({"fit": mtp_fit, "fit_exit": 1, "fail": "error: should never have launched"}));
    let err_mtp = client.ask("instance.resume", json!({"instance_id": "m"})).unwrap().expect_err("mtp_partial_split must refuse");
    assert_eq!(err_mtp.code.word(), "does_not_fit");
    assert_eq!(instance(&sup, "m").pause.as_ref().and_then(|p| p.port), Some(saved_port));

    // 4. Explicit `resume m --force` overrides `does_not_fit`, launches on the remembered port, and clears `pause`.
    set_how(json!({"fit": dnf_fit, "fit_exit": 1}));
    let (rc_force, cli_force) = run_cli(&["resume", "m", "--force"]);
    assert_eq!((rc_force, &cli_force["ok"]), (0, &json!(true)), "{cli_force}");
    let resumed = instance(&sup, "m");
    assert_eq!((resumed.port, resumed.pause), (Some(saved_port), None));
    assert!(resumed.state.answers());

    // 5. Slow pre-resume fit check holds no supervisor lock (`status` stays responsive), and `partial_gpu` resumes without `--force`.
    done(&sup, &sup.pause("m", true).unwrap());
    let partial_fit = recorded_fit(
        json!({"code": "fits", "plan": "device", "kv_format": "f16", "spare_bytes": 100}),
        Some(40),
        Some("Test GPU 16GB"),
        device_plan_with(40, 22, 40, "fits", "f16"),
        Value::Null,
    );
    set_how(json!({"fit": partial_fit, "fit_ms": 250}));
    let paths_bg = h.paths.clone();
    let resume_bg = std::thread::spawn(move || {
        let mut c2 = Client::find(&paths_bg).unwrap().unwrap();
        c2.ask("instance.resume", json!({"instance_id": "m"})).unwrap()
    });
    std::thread::sleep(Duration::from_millis(50));
    let t_st = Instant::now();
    assert!(client.ask("status", json!({})).unwrap().is_ok());
    assert!(t_st.elapsed() < Duration::from_millis(120), "status blocked during pre-resume fit: {:?}", t_st.elapsed());
    let op_partial = resume_bg.join().unwrap().expect("partial_gpu resumes");
    let done_partial = client.ask("operation.get", json!({"operation_id": op_partial["operation_id"], "wait": true})).unwrap().unwrap();
    assert_eq!(done_partial["phase"], json!("done"));
    assert_eq!(instance(&sup, "m").port, Some(saved_port));

    // 6. Unknown, incomplete (`unsupported_schema`), and absent fit results stay honest in `fit.check` while preserving `resume` compatibility.
    let unknown_fit = recorded_fit(
        json!({"code": "unknown", "plan": "host", "kv_format": null, "spare_bytes": null}),
        Some(40),
        None,
        Value::Null,
        Value::Null,
    );
    let mut unsupported_fit = unknown_fit.clone();
    unsupported_fit["schema_version"] = json!("xyntetik.runner.fit.v2");

    for (how_val, expected_fit_answer) in
        [(json!({"fit": unknown_fit}), Some("unknown")), (json!({"fit": unsupported_fit}), Some("incomplete")), (json!({}), None)]
    {
        done(&sup, &sup.pause("m", true).unwrap());
        set_how(how_val);
        let fit_res = client.ask("fit.check", json!({"profile_id": "m"})).unwrap();
        match expected_fit_answer {
            Some(ans) => assert_eq!(fit_res.unwrap()["answer"], json!(ans)),
            None => assert!(fit_res.is_err(), "absent fit must not fabricate a fits answer"),
        }
        let (rc_compat, v_compat) = run_cli(&["resume", "m"]);
        assert_eq!((rc_compat, &v_compat["ok"]), (0, &json!(true)), "{v_compat}");
        assert_eq!(instance(&sup, "m").port, Some(saved_port));
    }

    sup.shutdown(true).unwrap();
    sup.end();
}

#[test]
fn stale_profile_edit_during_delayed_resume_fit_or_launch_is_refused_and_preserves_pause() {
    let mut h = Home::new();
    h.limits.yield_quiet_interval = Duration::from_millis(80);
    h.limits.health_poll_starting = Duration::from_millis(40);
    h.limits.health_poll_serving = Duration::from_millis(80);
    h.limits.release_measure_poll = Duration::from_millis(40);
    h.limits.release_measure_limit = Duration::from_millis(200);

    let small_model = h.profile("m", json!({}), json!({"context": {"mode": "fixed", "tokens": 8192}, "slots": 1}));
    let huge_model = h.dir.path().join("huge.gguf");
    let dnf_fit = recorded_fit(
        json!({"code": "does_not_fit", "plan": "host", "kv_format": "f32", "spare_bytes": -8_000_000_000_i64}),
        Some(40),
        None,
        Value::Null,
        Value::Null,
    );
    std::fs::write(&huge_model, json!({"fit": dnf_fit, "fit_exit": 1, "fail": "error: launched unapproved huge model"}).to_string())
        .unwrap();
    h.made(&huge_model);

    let version_ms_file = h.paths.versions().join("1.25.1/version_ms");
    std::fs::write(&version_ms_file, "0").unwrap();
    h.made(&version_ms_file);

    let (sup, _guard, mut client) = serve_in_background(&h, h.outside());
    let started = serving(&sup, "m");
    let (orig_id, saved_port) = (started.instance_id.clone(), started.port.unwrap());
    done(&sup, &sup.pause("m", true).unwrap());

    // Window 1: `m` starts fitting (`small_model`, delayed 250 ms in `--info fit`).
    // Mid-fit, another client edits profile `m` to point at `huge_model` (`does_not_fit`).
    // The stale fit result must be refused (`profile_conflict`), spawning zero server and keeping `pause`.
    let fits_fit = recorded_fit(
        json!({"code": "fits", "plan": "host", "kv_format": "f16", "spare_bytes": 4_000_000_000_i64}),
        Some(32),
        None,
        Value::Null,
        Value::Null,
    );
    std::fs::write(&small_model, json!({"fit": fits_fit, "fit_ms": 250}).to_string()).unwrap();

    let paths_bg = h.paths.clone();
    let resume_during_fit = std::thread::spawn(move || {
        let mut c2 = Client::find(&paths_bg).unwrap().unwrap();
        c2.ask("instance.resume", json!({"instance_id": "m"})).unwrap()
    });
    std::thread::sleep(Duration::from_millis(60));
    let edit1 = client
        .ask("profile.set", json!({"profile_id": "m", "changes": [format!("model.path={}", huge_model.display()), "server.slots=2"]}))
        .unwrap()
        .expect("profile.set must not wait on unlocked fit subprocess");
    assert_eq!(edit1["revision"], json!(1));

    let stale_err = resume_during_fit.join().unwrap().expect_err("stale profile after fit must be refused");
    assert_eq!(stale_err.code.word(), "profile_conflict", "{stale_err}");
    let after1 = instance(&sup, "m");
    assert_eq!((after1.instance_id.as_str(), after1.pid, after1.failure), (orig_id.as_str(), None, None));
    assert_eq!(after1.pause.as_ref().and_then(|p| p.port), Some(saved_port));

    // Asking `resume` again now checks the updated `huge_model` profile and refuses with `does_not_fit`.
    let fresh_err = client.ask("instance.resume", json!({"instance_id": "m"})).unwrap().expect_err("huge_model does not fit");
    assert_eq!(fresh_err.code.word(), "does_not_fit");
    assert_eq!(instance(&sup, "m").pause.as_ref().and_then(|p| p.port), Some(saved_port));

    // Window 2: Point `m` back at `small_model` (fast fit), but delay `do_start` -> `launch` (`version_ms = 250`)
    // and edit profile `m` to `huge_model` after `instance.resume` returns the queued operation!
    client
        .ask("profile.set", json!({"profile_id": "m", "changes": [format!("model.path={}", small_model.display()), "server.slots=1"]}))
        .unwrap()
        .unwrap();
    std::fs::write(&small_model, json!({"fit": fits_fit, "fit_ms": 0}).to_string()).unwrap();

    let res_op = {
        // Trigger `resume` with `version_ms` active for `launch`'s `check_version` step:
        // first run fit quickly (0 ms), then delay `--version` in `launch` by setting `version_ms` right as `launch` runs,
        // or set `version_ms` to 180 ms (fast enough for fit's check_version + launch's check_version).
        std::fs::write(&version_ms_file, "220").unwrap();
        let op = client.ask("instance.resume", json!({"instance_id": "m"})).unwrap().expect("fit passed before launch");
        // Now `Kind::Resume` is in `do_start` -> `launch`'s 220 ms `check_version`; edit profile `m` to `huge_model`!
        client
            .ask("profile.set", json!({"profile_id": "m", "changes": [format!("model.path={}", huge_model.display())]}))
            .unwrap()
            .unwrap();
        op
    };
    let waited = client.ask("operation.get", json!({"operation_id": res_op["operation_id"], "wait": true})).unwrap().unwrap();
    std::fs::write(&version_ms_file, "0").unwrap();
    assert_eq!(waited["phase"], json!("failed"), "{waited}");
    assert_eq!(waited["error"]["code"], json!("profile_conflict"), "{waited}");
    let after2 = instance(&sup, "m");
    assert_eq!((after2.pid, after2.failure), (None, None));
    assert_eq!(after2.pause.as_ref().and_then(|p| p.port), Some(saved_port));

    // Once the profile stops changing and fits (`small_model`), `resume` succeeds on `saved_port` and clears `pause`.
    client.ask("profile.set", json!({"profile_id": "m", "changes": [format!("model.path={}", small_model.display())]})).unwrap().unwrap();
    // Also verify `Client::ask` / CLI waits cleanly across a multi-second fit (e.g. 1.2s) with no premature timeout.
    std::fs::write(&small_model, json!({"fit": fits_fit, "fit_ms": 1200}).to_string()).unwrap();
    let cli_ok = guard::command(h.dir.path(), DOJO_RUNNER).args(["resume", "m", "--json"]).output().unwrap();
    assert_eq!(cli_ok.status.code(), Some(0));
    let resumed = instance(&sup, "m");
    assert_eq!((resumed.port, resumed.pause), (Some(saved_port), None));
    assert!(resumed.state.answers());
}

#[test]
fn the_previous_model_is_restored_only_from_a_complete_cache_entry() {
    let h = Home::new();
    let old = h.dir.path().join(".dojo/runner");
    std::fs::create_dir(&old).unwrap();
    let gguf = h.dir.path().join("model-Q8_0.gguf");
    let list = h.dir.path().join("cached.json");
    std::fs::write(&gguf, b"gguf").unwrap();
    std::fs::write(old.join("model"), "org/sample:Q8_0\n").unwrap();
    std::fs::write(old.join("context"), "65536\n").unwrap();
    let mut inventory = json!({"schema_version":"xyntetik.runner.cached.v1","cache_root":h.dir.path(),"models":[],"errors":[]});
    std::fs::write(&list, inventory.to_string()).unwrap();
    for file in [&gguf, &list, &old.join("model"), &old.join("context")] {
        h.made(file);
    }
    install_script(
        &h,
        "1.25.2",
        &format!(
            r#"
case "$*" in
    --version) echo "runner 1.25.2";;
    "cached --json --sizes-only") cat "{}";;
    *) exit 5;;
esac"#,
            list.display()
        ),
    );
    let (_sup, _guard, mut client) = serve_in_background(&h, h.outside());
    let ask = |c: &mut Client| c.ask("profile.import", json!({})).unwrap().unwrap();
    let pending = ask(&mut client);
    assert_eq!(pending, json!({"previous_model":"org/sample:Q8_0","previous_context":65536,"imported":false}));
    assert!(!h.paths.runner.join("roles.json").exists());
    inventory["models"] = json!([{"repo":"org/sample","complete":true,"auxiliary":false,"path":gguf,
                                "files":[{"path":gguf,"relative_path":"model-Q8_0.gguf"}]}]);
    std::fs::write(&list, inventory.to_string()).unwrap();
    assert_eq!(ask(&mut client)["imported"], true);
    assert_eq!(ask(&mut client), json!({}));
    let roles = client.ask("role.list", json!({})).unwrap().unwrap();
    assert_eq!(roles["roles"]["primary"]["profile_id"], "previous");
    let doc = client.ask("profile.get", json!({"profile_id":"previous"})).unwrap().unwrap();
    assert_eq!(doc["server"]["context"]["tokens"], 65536);
    assert_eq!(doc["model"]["path"], json!(gguf));
    assert_eq!(std::fs::read_to_string(old.join("model")).unwrap(), "org/sample:Q8_0\n");
    assert_eq!(std::fs::read_to_string(old.join("context")).unwrap(), "65536\n");
}
