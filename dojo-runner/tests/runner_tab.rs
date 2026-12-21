//! What the app's Runner tab asks to fill its model list and its preview: `model.choices`, the models this computer
//! can run without a download, and `fit.preview`, what a start of one would choose now. Tested offline with
//! scripted Runner stand-ins; neither starts a server, fetches or writes anything.
mod common;
use common::*;
use dojo_runner::client::Client;
use dojo_runner::contract::Code;
use dojo_runner::fit::PreviewAsk;
use dojo_runner::server;
use dojo_runner::supervisor::Supervisor;
use serde_json::{Value, json};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

fn install_script(h: &Home, version: &str, body: &str) {
    let dir = h.paths.versions().join(version);
    std::fs::create_dir_all(&dir).unwrap();
    let bin = dir.join("runner");
    std::fs::write(&bin, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o755)).unwrap();
    h.made(&bin);
}

fn file(h: &Home, path: &Path, text: &str) {
    std::fs::create_dir_all(path.parent().unwrap()).unwrap();
    std::fs::write(path, text).unwrap();
    h.made(path);
}

/// A fit object of Runner's shape, with the layers on the card for the format named.
fn fit(verdict: &str, kv: &str, on_card: i64, trained: i64) -> Value {
    json!({"schema_version": "xyntetik.runner.fit.v1",
        "model": {"architecture": "qwen3", "layers": 40, "experts": 0, "experts_used": 0, "sparse": false, "nextn_blocks_declared": 0},
        "context": {"requested": null, "effective": 4096, "trained": trained},
        "machine": {"available_ram_bytes": 64_000_000_000_u64, "gpu": "Test GPU"},
        "verdict": {"code": verdict, "plan": "device", "kv_format": kv},
        "plans": {"device": {"placement": {"per_kv_format": {kv: {"gpu_layers": on_card, "layers": 40}}}}},
        "gates": [], "notes": []})
}

fn ask(v: Value) -> PreviewAsk {
    serde_json::from_value(v).unwrap()
}

fn preview(s: &Arc<Supervisor>, v: Value) -> Value {
    s.fit_preview_until(&ask(v), &|| false).unwrap()
}

fn listed<'a>(answer: &'a Value, path: &Path) -> Option<&'a Value> {
    answer["models"].as_array().unwrap().iter().find(|m| m["path"] == json!(path))
}

#[test]
fn the_list_has_complete_cached_models_and_every_profiles_model_and_asks_no_fit() {
    let h = Home::new();
    let cache = h.dir.path().join("hf-cache");
    let cached = cache.join("org--coder/coder-q8.gguf");
    let auxiliary = cache.join("org--coder/mmproj.gguf");
    let partial = cache.join("org--big/big-q4.gguf");
    for p in [&cached, &auxiliary, &partial] {
        file(&h, p, "gguf");
    }
    // A split model outside the cache, its two parts beside each other; a profile whose file is gone; one that
    // cannot be read.
    let first = h.dir.path().join("models/split-00001-of-00002.gguf");
    file(&h, &first, "123");
    file(&h, &h.dir.path().join("models/split-00002-of-00002.gguf"), "4567");
    let gone = h.dir.path().join("models/gone.gguf");
    // A name that promises many parts, with one there.
    let promise = h.dir.path().join("models/huge-00001-of-99999.gguf");
    file(&h, &promise, "12");
    h.profile_for("promise", &promise, json!({}));
    h.profile_for("alpha", &cached, json!({"context": {"mode": "auto"}}));
    h.profile_for("local", &first, json!({"context": {"mode": "fixed", "tokens": 32768}, "kv": "q8"}));
    h.profile_for("missing", &gone, json!({}));
    file(&h, &h.paths.profiles().join("broken.json"), "{");

    let calls = h.dir.path().join("calls");
    let payload = h.dir.path().join("cached.json");
    file(&h, &calls, "");
    let doc = json!({"schema_version": "xyntetik.runner.cached.v1", "cache_root": cache, "errors": [{"error": "one entry is unreadable"}],
    "models": [
        {"path": cached, "repo": "org/coder", "size_bytes": 8_000_000_000_u64, "complete": true, "auxiliary": false,
         "files": [{"path": cached}]},
        {"path": auxiliary, "repo": "org/coder", "size_bytes": 600_000_000_u64, "complete": true, "auxiliary": true, "files": []},
        {"path": partial, "repo": "org/big", "size_bytes": 1_000_u64, "complete": false, "auxiliary": false, "files": []}
    ]});
    file(&h, &payload, &doc.to_string());
    install_script(
        &h,
        "1.25.2",
        &format!(
            r#"if [ "$1" = "--version" ]; then echo "runner 1.25.2"; exit 0; fi
echo "$@" >> "{}"
cat "{}""#,
            calls.display(),
            payload.display()
        ),
    );
    let s = h.supervisor();
    let v = s.model_choices().unwrap();
    assert_eq!(v["runner_version"], json!("1.25.2"), "{v}");
    assert_eq!(v["cache_root"], json!(cache));
    assert!(v["free_disk_bytes"].as_u64().is_some(), "{v}");
    assert!(v["total_disk_bytes"].as_u64().is_some_and(|t| t >= v["free_disk_bytes"].as_u64().unwrap()), "{v}");
    let models = v["models"].as_array().unwrap();
    assert_eq!(models.len(), 4, "the cached model, the split model, the promising one and the gone one: {v}");
    let c = listed(&v, &cached).unwrap();
    assert_eq!(
        (&c["name"], &c["repo"], &c["bytes"], &c["complete"], &c["in_cache"], &c["profiles"]),
        (&json!("coder-q8.gguf"), &json!("org/coder"), &json!(8_000_000_000_u64), &json!(true), &json!(true), &json!(["alpha"]))
    );
    let split = listed(&v, &first).unwrap();
    assert_eq!(
        (&split["bytes"], &split["parts"], &split["complete"], &split["in_cache"], &split["profiles"]),
        (&json!(7), &json!(2), &json!(true), &json!(false), &json!(["local"])),
        "both parts are counted: {split}"
    );
    let p = listed(&v, &promise).unwrap();
    assert_eq!((&p["bytes"], &p["parts"], &p["complete"]), (&json!(2), &json!(99_999), &json!(false)), "{p}");
    let g = listed(&v, &gone).unwrap();
    assert_eq!((&g["bytes"], &g["complete"]), (&Value::Null, &json!(false)));
    assert!(listed(&v, &auxiliary).is_none() && listed(&v, &partial).is_none(), "{v}");
    let profiles = v["profiles"].as_array().unwrap();
    let by = |id: &str| profiles.iter().find(|p| p["profile_id"] == id).unwrap().clone();
    assert_eq!((by("alpha")["context"].clone(), by("alpha")["path"].clone()), (json!("auto"), json!(cached)));
    assert_eq!((by("local")["context"].clone(), by("local")["kv"].clone()), (json!(32768), json!("q8")));
    assert!(by("broken")["error"].as_str().is_some_and(|e| !e.is_empty()), "{v}");
    assert!(v["errors"].as_array().unwrap().contains(&json!("one entry is unreadable")), "{v}");
    // One question to Runner, for the sizes of its cache: no fit, no digests.
    assert_eq!(std::fs::read_to_string(&calls).unwrap().trim(), "cached --json --sizes-only");

    // A cache that cannot be read leaves the profiles' models in the list, and says why.
    std::fs::write(&payload, "not json").unwrap();
    let v = s.model_choices().unwrap();
    assert_eq!(v["models"].as_array().unwrap().len(), 4, "{v}");
    assert_eq!(listed(&v, &cached).unwrap()["in_cache"], json!(false), "known from a profile now: {v}");
    assert!(v["errors"][0].as_str().unwrap().starts_with("Runner's download cache could not be read"), "{v}");
    assert_eq!((&v["free_disk_bytes"], &v["total_disk_bytes"]), (&Value::Null, &Value::Null));
}

#[test]
fn a_preview_of_an_automatic_context_tells_each_size_asked_and_the_one_a_start_takes() {
    let h = Home::new();
    // 262144 is above the trained context and is not told; the trained 200000 and 131072 leave layers on the CPU;
    // 65536 fits with q8.
    let how = json!({"fit_at": {
        "262144": fit("fits", "f16", 40, 200_000),
        "200000": fit("fits", "f16", 20, 200_000),
        "131072": fit("fits", "f16", 30, 200_000),
        "65536": fit("fits_with_kv", "q8", 40, 200_000),
        "32768": fit("fits", "f16", 40, 200_000),
    }});
    let model = h.profile("main", how, json!({"context": {"mode": "fixed", "tokens": 32768}, "kv": "auto"}));
    let s = h.supervisor();

    // A file, as a new profile from the tab would hold it: auto unless asked otherwise.
    let v = preview(&s, json!({"path": model}));
    assert_eq!(v["chosen"], json!({"tokens": 65536, "kv": "q8", "may_page": false}), "{v}");
    assert_eq!(v["trained_context"], json!(200_000));
    assert_eq!(
        v["steps"],
        json!([
            {"context": 200000, "answer": "fits", "kv_format": "f16", "auto_takes": false},
            {"context": 131072, "answer": "fits", "kv_format": "f16", "auto_takes": false},
            {"context": 65536, "answer": "fits_with_kv", "kv_format": "q8", "auto_takes": true}
        ]),
        "{v}"
    );
    assert_eq!(
        (&v["answer"], &v["question"]["context"], &v["question"]["context_mode"]),
        (&json!("fits_with_kv"), &json!(65536), &json!("auto"))
    );

    // A saved profile keeps its own fixed context, or takes the one the tab asks about. Its file is unchanged.
    let saved = std::fs::read(h.paths.profiles().join("main.json")).unwrap();
    let v = preview(&s, json!({"profile_id": "main"}));
    assert_eq!((&v["chosen"], &v["question"]["context_mode"]), (&Value::Null, &json!("fixed")), "{v}");
    assert_eq!(v["steps"], json!([{"context": 32768, "answer": "fits", "kv_format": "f16", "auto_takes": null}]), "{v}");
    let v = preview(&s, json!({"profile_id": "main", "context": "auto"}));
    assert_eq!(v["chosen"]["tokens"], json!(65536), "{v}");
    let v = preview(&s, json!({"profile_id": "main", "context": 131072}));
    // A fixed context starts as asked, with what does not fit on the card on the CPU: the answer says so, and no
    // step claims that a start would not happen. The trained context is there to compare with.
    assert_eq!(
        (&v["answer"], &v["steps"][0]["auto_takes"], &v["trained_context"]),
        (&json!("partial_gpu"), &Value::Null, &json!(200_000)),
        "{v}"
    );
    assert_eq!(std::fs::read(h.paths.profiles().join("main.json")).unwrap(), saved);
    assert!(s.instances().unwrap().is_empty(), "nothing was started");
}

#[test]
fn a_preview_without_a_file_is_incomplete_and_a_wrong_question_is_refused() {
    let h = Home::new();
    let s = h.supervisor();
    let v = preview(&s, json!({"path": h.dir.path().join("nowhere.gguf"), "context": 8192}));
    assert_eq!(
        (&v["answer"], &v["missing"][0]["code"], &v["steps"], &v["chosen"]),
        (&json!("incomplete"), &json!("not_found"), &json!([]), &Value::Null),
        "{v}"
    );
    for wrong in [
        json!({}),
        json!({"profile_id": "a", "path": "/m.gguf"}),
        json!({"path": "relative.gguf"}),
        json!({"path": "/m.gguf", "context": "large"}),
        json!({"path": "/m.gguf", "context": 0}),
    ] {
        let e = s.fit_preview_until(&ask(wrong.clone()), &|| false).unwrap_err();
        assert_eq!(e.code, Code::InvalidRequest, "{wrong}: {e:?}");
    }
    assert!(serde_json::from_value::<PreviewAsk>(json!({"path": "/m.gguf", "kv": "q8"})).is_err(), "an unknown field is refused");
}

struct ServerGuard(Arc<Supervisor>);

impl Drop for ServerGuard {
    fn drop(&mut self) {
        let _ = self.0.shutdown(true);
        self.0.end();
    }
}

#[test]
fn the_app_asks_both_over_its_socket() {
    let h = Home::new();
    let model: PathBuf = h.profile("main", json!({"fit": fit("fits", "f16", 40, 32768)}), json!({"context": {"mode": "auto"}}));
    guard::clear(h.dir.path());
    let only = server::only_one(&h.paths).unwrap().expect("free lock");
    let sup = h.supervisor();
    let bg = sup.clone();
    let paths = h.paths.clone();
    std::thread::spawn(move || {
        let _ = server::serve(bg, &paths, only);
    });
    let _guard = ServerGuard(sup.clone());
    until("socket answers", Duration::from_secs(5), || Client::find(&h.paths).ok().flatten().is_some());
    let mut client = Client::find(&h.paths).unwrap().unwrap();
    let choices = client.ask("model.choices", json!({})).unwrap().unwrap();
    assert!(listed(&choices, &model).is_some(), "{choices}");
    let refused = client.ask("model.choices", json!({"digests": true})).unwrap().unwrap_err();
    assert_eq!(refused.code, Code::InvalidRequest);
    let v = client.ask("fit.preview", json!({"path": model})).unwrap().unwrap();
    assert_eq!((&v["chosen"]["tokens"], &v["answer"]), (&json!(32768), &json!("fits")), "{v}");
}

/// What the stand-in Runner was started with: its words, or nothing when it never started.
fn words_of(m: &Path) -> String {
    let given = std::fs::read_to_string(format!("{}.env", m.display())).unwrap_or_default();
    given.lines().find_map(|l| l.strip_prefix("(args: ").map(|w| w.trim_end_matches(')').to_string())).unwrap_or_default()
}

/// The preview of `name`'s automatic context, and then a real start of it with the stand-in Runner: the same
/// context, the same cache format and the same warning.
fn preview_then_start(h: &Home, s: &Arc<Supervisor>, name: &str, model: &Path) -> (Value, String, Value) {
    let v = preview(s, json!({"profile_id": name}));
    let op = s.start(name, Some(name), None, dojo_runner::contract::StartedBy::Cli).unwrap();
    assert_eq!(done(s, &op).phase, dojo_runner::contract::Phase::Done, "{name}");
    let listed = serde_json::to_value(instance(s, name)).unwrap();
    let _ = h;
    let words = words_of(model);
    let launch = &v["launch"];
    assert!(Path::new(launch["binary"].as_str().unwrap()).is_absolute());
    let args = launch["arguments"].as_array().unwrap().iter().map(|arg| arg.as_str().unwrap()).collect::<Vec<_>>().join(" ");
    let expected = args
        .replace("--port PORT", &format!("--port {}", listed["port"]))
        .replace("--parent-pid PID", &format!("--parent-pid {}", std::process::id()));
    assert_eq!(expected, words);
    (v, words, listed)
}

#[test]
fn the_preview_includes_settings_only_used_when_serving() {
    let h = Home::new();
    let s = h.supervisor();
    let how = json!({"fit":fit("fits", "f16", 40, 32768)});
    let model = h.profile("idle", how, json!({"context":{"mode":"fixed","tokens":8192}, "idle_unload_s":120}));
    let (_, words, _) = preview_then_start(&h, &s, "idle", &model);
    assert!(words.ends_with("-c 8192 --ttl 120"));
}

#[test]
fn the_preview_and_a_start_take_the_same_largest_fitting_size() {
    let h = Home::new();
    let s = h.supervisor();
    let pages = fit("pages", "fp4", 10, 262_144);

    // Only a size below the old smallest fits: 8192, found before falling back to paging.
    let small =
        h.profile("small", json!({"fit": pages, "fit_at": {"8192": fit("fits", "q8", 40, 262_144)}}), json!({"context": {"mode": "auto"}}));
    let (v, words, listed) = preview_then_start(&h, &s, "small", &small);
    assert_eq!(v["chosen"], json!({"tokens": 8192, "kv": null, "may_page": false}), "{v}");
    let asked: Vec<Value> = v["steps"].as_array().unwrap().iter().map(|s| s["context"].clone()).collect();
    assert_eq!(asked, [262_144, 131_072, 65_536, 32_768, 16_384, 8_192].map(|n| json!(n)), "{v}");
    assert!(words.ends_with(&format!("-m {} -c 8192", small.display())), "{words}");
    assert_eq!(listed["asked"]["context"], json!(8192), "{listed}");
    assert!(!listed["warnings"].as_array().unwrap().iter().any(|w| w == "context_may_page"), "{listed}");

    // A trained context between the presets is asked, and taken when it fits.
    let trained = fit("pages", "fp4", 10, 100_000);
    let between = h.profile(
        "between",
        json!({"fit": trained, "fit_at": {"100000": fit("fits", "f16", 40, 100_000)}}),
        json!({"context": {"mode": "auto"}}),
    );
    let (v, words, listed) = preview_then_start(&h, &s, "between", &between);
    assert_eq!(v["chosen"]["tokens"], json!(100_000), "{v}");
    assert_eq!(v["steps"][0]["context"], json!(100_000), "262144 is above the trained context and is not told: {v}");
    assert!(words.ends_with("-c 100000"), "{words}");
    assert_eq!(listed["asked"]["context"], json!(100_000));

    // Nothing fits: the preview says a start pages at 16384, and a start does.
    let none = h.profile("none", json!({"fit": pages}), json!({"context": {"mode": "auto"}}));
    let (v, words, listed) = preview_then_start(&h, &s, "none", &none);
    assert_eq!(v["chosen"], json!({"tokens": 16384, "kv": "q8", "may_page": true}), "{v}");
    assert_eq!(v["steps"].as_array().unwrap().len(), 7, "every preset was asked: {v}");
    assert_eq!(v["question"]["context"], json!(16384), "the estimate is the one for the size taken: {v}");
    assert!(words.ends_with("-c 16384 --kv q8"), "{words}");
    assert!(listed["warnings"].as_array().unwrap().iter().any(|w| w == "context_may_page"), "{listed}");
}

#[test]
fn the_sizes_of_an_automatic_context() {
    use dojo_runner::fit::auto_sizes;
    assert_eq!(auto_sizes(None), [262_144, 131_072, 65_536, 32_768, 16_384, 8_192, 4_096]);
    assert_eq!(auto_sizes(Some(1_048_576)), auto_sizes(None), "none above the largest preset");
    assert_eq!(auto_sizes(Some(100_000)), [100_000, 65_536, 32_768, 16_384, 8_192, 4_096]);
    assert_eq!(auto_sizes(Some(32_768)), [32_768, 16_384, 8_192, 4_096]);
    assert_eq!(auto_sizes(Some(2_048)), [2_048]);
}

#[test]
fn inventory_follows_a_link_only_at_the_cache_root() {
    let h = Home::new();
    let storage = h.dir.path().join("drive");
    std::fs::create_dir(&storage).unwrap();
    let link = h.dir.path().join(".cache/xyntetik-runner/hf");
    std::fs::create_dir_all(link.parent().unwrap()).unwrap();
    std::os::unix::fs::symlink(&storage, &link).unwrap();
    let mut env = h.outside().around;
    for explicit in [false, true] {
        if explicit {
            env.insert("RUNNER_HF_CACHE".into(), link.clone().into_os_string());
        }
        let inventory = dojo_runner::fit::inventory(&h.paths, &env, &h.limits, false).unwrap();
        assert_eq!(inventory["cache_root"], json!(storage.canonicalize().unwrap()));
    }
}

#[test]
fn the_model_picker_includes_the_default_cache_without_redirecting_downloads() {
    let h = Home::new();
    let local = h.dir.path().join("old/ink.gguf");
    file(&h, &local, "model");
    let primary = h.dir.path().join("chosen");
    let saved = h.dir.path().join("old");
    let item = json!({"path":local,"complete":true,"size_bytes":5});
    for (name, root, models) in
        [("chosen.json", &primary, json!([])), ("old.json", &saved, json!([item.clone(), item, {"path":"/partial.gguf","complete":false}]))]
    {
        let doc = json!({"schema_version":"xyntetik.runner.cached.v1","cache_root":root,"errors":[],"models":models});
        file(&h, &h.dir.path().join(name), &doc.to_string());
    }
    install_script(
        &h,
        "1.25.2",
        r#"if [ "$1" = "--version" ]; then echo "runner 1.25.2"; exit 0; fi
if [ -n "$RUNNER_HF_CACHE" ]; then cat "$HOME/chosen.json"; else cat "$HOME/old.json"; fi"#,
    );
    let mut env = h.outside().around;
    env.insert("RUNNER_HF_CACHE".into(), primary.clone().into_os_string());
    let choices = dojo_runner::fit::choices(&h.paths, &env, &h.limits);
    assert_eq!(choices["cache_root"], json!(primary));
    assert_eq!(choices["models"].as_array().unwrap().len(), 1, "{choices}");
    assert!(listed(&choices, &local).is_some());
    let inventory = dojo_runner::fit::inventory(&h.paths, &env, &h.limits, false).unwrap();
    assert_eq!(inventory["models"], json!([]));
}

#[test]
fn inkling_cuda_is_opt_in_and_uses_its_own_placement_schema() {
    let h = Home::new();
    let path = h.dir.path().join("model.gguf");
    file(&h, &path, "gguf");
    let mut cpu = fit("fits", "f32", 0, 131072);
    cpu["model"]["architecture"] = json!("inkling2_loop");
    cpu["verdict"]["plan"] = json!("host");
    cpu["plans"]["device"] = Value::Null;
    let mut gpu = cpu.clone();
    gpu["verdict"]["plan"] = json!("device");
    gpu["plans"]["device"] = json!({"placement":{"budget_bytes":16000,"backend":"cuda","per_kv_format":null}});
    gpu["detail"] = json!({"inkling2_loop":{"device":{"placed":"all_weights","device_weight_bytes":9000,"non_weight_bytes":1500}}});
    install_script(
        &h,
        "1.26.0",
        &format!(
            r#"
if [ "$1" = "--version" ]; then echo "runner 1.26.0"; exit 0; fi
if [ "$RUNNER_INKLING2_CUDA" = 1 ]; then echo '{gpu}'; else echo '{cpu}'; fi"#
        ),
    );
    let s = h.supervisor();
    let a = preview(&s, json!({"path":path}));
    assert_eq!(a["fit"]["verdict"]["plan"], "host");
    assert_eq!(a["cuda_opt_in"], cfg!(target_os = "linux"));
    let b = preview(&s, json!({"path":path,"inkling2_cuda":true}));
    let global = preview(&s, json!({"path":path,"cuda_opt_in":true}));
    if cfg!(target_os = "macos") {
        assert_eq!(global["question"]["inkling2_cuda"], false);
        assert_eq!(global["launch"]["environment"], json!({}));
        return;
    }
    assert_eq!(global["question"]["inkling2_cuda"], true);
    assert_eq!(a["launch"]["environment"], json!({}));
    assert_eq!(global["launch"]["environment"], json!({"RUNNER_INKLING2_CUDA":"1"}));
    assert_eq!(global["chosen"], b["chosen"]);
    assert_eq!(b["chosen"]["tokens"], 131072);
    assert_eq!(b["chosen"]["may_page"], false);
    assert_eq!(b["estimated_bars"][0]["memory"], "vram");
    assert_eq!(b["estimated_bars"][0]["parts"][1]["bytes"], 1500);
    assert_eq!(preview(&s, json!({"path":path}))["fit"]["verdict"]["plan"], "host");
}

#[test]
fn inkling_auto_checks_actual_expert_placement_and_the_cache_it_will_use() {
    use dojo_runner::fit::{fits_at, interpret_fit_v1};
    let mut raw = fit("fits", "f32", 0, 262144);
    raw["model"]["architecture"] = json!("inkling2_loop");
    raw["plans"]["device"] = json!({"placement":{"budget_bytes":32000,"backend":"cuda"}});
    raw["detail"] = json!({"inkling2_loop":{"cache_kv_format":"f32",
        "device":{"placed":"all_weights","device_weight_bytes":12000,"non_weight_bytes":4000,"ladder_stacks":3,"ladder_bytes":2000}}});
    // Runner can say all_weights when some expert stacks still live on the host.
    assert_eq!(fits_at(&raw, None), None);
    let shown = interpret_fit_v1(json!({}), "1.26.0".into(), vec![], raw.clone());
    assert_eq!(shown["answer"], "partial_gpu");
    raw["verdict"] = json!({"plan":"device","code":"fits_with_kv","kv_format":"q8"});
    assert_eq!(fits_at(&raw, None), Some(Some("q8".into())));
    assert_eq!(fits_at(&raw, Some("f32")), None);
    raw["detail"]["inkling2_loop"]["cache_kv_format"] = json!("q8");
    assert_eq!(fits_at(&raw, Some("q8")), None);
    raw["detail"]["inkling2_loop"]["device"]["ladder_stacks"] = json!(0);
    raw["detail"]["inkling2_loop"]["device"]["ladder_bytes"] = json!(0);
    assert_eq!(fits_at(&raw, Some("q8")), Some(None));
    raw["detail"]["inkling2_loop"]["device"]["placed"] = json!("experts_on_host");
    assert_eq!(fits_at(&raw, None), None);
}

#[test]
fn auto_uses_only_an_advertised_full_offload_format_and_reports_its_own_bytes() {
    use dojo_runner::fit::{fits_at, interpret_fit_v1};
    let mut raw = fit("fits", "f16", 35, 65536);
    let p = &mut raw["plans"]["device"]["placement"];
    p["full_offload_kv_format"] = json!("q8");
    p["budget_bytes"] = json!(16000);
    p["per_kv_format"]["q8"] = json!({"gpu_layers":40,"layers":40,"host_bytes":90,"device_bytes":800,"device_weight_bytes":700});
    raw["plans"]["device"]["required_host_bytes"] = json!(170);
    assert_eq!(fits_at(&raw, None), Some(Some("q8".into())));
    assert_eq!(fits_at(&raw, Some("f16")), None);
    let v = interpret_fit_v1(json!({"kv":"q8"}), "1.26.0".into(), vec![], raw);
    assert_eq!(v["gpu_layers"], 40);
    assert_eq!(v["kv_format"], "q8");
    assert_eq!(v["fit"]["verdict"]["kv_format"], "f16");
    assert_eq!(v["estimated_bars"][0]["parts"][0]["bytes"], 700);
    assert_eq!(v["estimated_bars"][1]["parts"][0]["bytes"], 90);
}

#[test]
fn a_resolved_model_folder_in_the_fit_reply_is_the_same_file() {
    let h = Home::new();
    let folder = h.dir.path().join("models");
    let alias = h.dir.path().join("external");
    std::fs::create_dir(&folder).unwrap();
    std::os::unix::fs::symlink(&folder, &alias).unwrap();
    h.made(&alias);
    let mut raw = fit("fits", "f16", 40, 65536);
    raw["path"] = json!(folder.canonicalize().unwrap().join("one.gguf"));
    file(&h, &folder.join("one.gguf"), &json!({"fit":raw}).to_string());
    h.profile_for("one", &alias.join("one.gguf"), json!({"context":{"mode":"auto"}}));
    let reply = h.supervisor().fit_preview_until(&ask(json!({"profile_id":"one"})), &|| false).unwrap();
    assert_eq!(reply["answer"], "fits");
}

#[test]
fn a_different_file_in_the_fit_reply_is_never_used() {
    let h = Home::new();
    let mut raw = fit("fits", "f16", 40, 65536);
    raw["path"] = json!("/a/different/model.gguf");
    let model = h.profile("one", json!({"fit":raw}), json!({"context":{"mode":"auto"}}));
    let err = h.supervisor().fit_preview_until(&ask(json!({"path":model})), &|| false).unwrap_err();
    assert!(err.message.contains("different model"), "{err:?}");
}

#[test]
fn the_catalog_names_exact_gguf_sets_accepted_by_the_header_check() {
    use dojo_runner::hub::{parse_spec, select};
    let entries: Vec<Value> = serde_json::from_str(include_str!("../models.json")).unwrap();
    let mut keys = std::collections::BTreeSet::new();
    assert!(!entries.is_empty());
    for model in entries {
        let name = model["spec"].as_str().unwrap();
        assert!(keys.insert(name.to_owned()));
        let parsed = parse_spec(name).unwrap();
        let files = serde_json::from_value::<Vec<String>>(model["files"].clone()).unwrap();
        assert_eq!(select(&files, parsed.tag.as_deref()).unwrap(), files, "{name}");
        assert!(model["bytes"].as_u64().unwrap() > 0 && model["sparse"].is_boolean());
    }
}

#[test]
fn the_fit_identifies_cuda_opt_in_and_keeps_context_extension_explicit() {
    let h = Home::new();
    let path = h.dir.path().join("renamed.gguf");
    file(&h, &path, "gguf");
    let mut normal = fit("fits", "f16", 40, 1048576);
    normal["model"]["architecture"] = json!("qwen4exp");
    normal["context"]["cap"] = json!(33215);
    normal["context"]["effective"] = json!(33215);
    let mut extended = normal.clone();
    extended["context"]["cap"] = json!(1048576);
    extended["context"]["effective"] = json!(1048576);
    let script = format!(
        r#"
if [ "$1" = "--version" ]; then echo "runner 1.26.0"; exit 0; fi
test -z "$RUNNER_INKLING2_CUDA" || exit 4
if [ "$RUNNER_QWEN4_CTX_CAP" = "1048576" ] && [ "$8" = "1048576" ]; then echo '{extended}'; else echo '{normal}'; fi"#
    );
    install_script(&h, "1.26.0", &script);
    let s = h.supervisor();
    let v = preview(&s, json!({"path":path}));
    assert_eq!(v["cuda_opt_in"], false);
    assert_eq!(v["chosen"]["tokens"], 33215);
    assert_eq!(v["extended_context"], true);
    let global = preview(&s, json!({"path":path,"cuda_opt_in":true}));
    assert_eq!(global["chosen"], v["chosen"]);
    assert_eq!(global["question"]["inkling2_cuda"], false);
    let x = preview(&s, json!({"path":path, "context":1048576,"qwen4_extended_context":true}));
    assert_eq!(x["context"], 1048576);
    assert_eq!(x["question"]["qwen4_extended_context"], true);
}

#[test]
fn an_extended_window_needs_a_matching_plan_at_preview_and_start() {
    let h = Home::new();
    let s = h.supervisor();
    let server = json!({"context":{"mode":"fixed", "tokens":1048576}, "qwen4_extended_context":true});
    let mut plan = fit("fits", "f16", 40, 1048576);
    plan["model"]["architecture"] = json!("qwen4exp");
    plan["context"]["cap"] = json!(1048576);
    plan["context"]["effective"] = json!(1048576);
    let path = h.profile("wide", json!({"fit":plan}), server.clone());
    let (v, words, _) = preview_then_start(&h, &s, "wide", &path);
    assert_eq!(v["question"]["qwen4_extended_context"], true);
    assert!(words.ends_with("-c 1048576"));
    assert_eq!(v["launch"]["environment"], json!({"RUNNER_QWEN4_CTX_CAP":"1048576"}));
    let env = std::fs::read_to_string(path.with_extension("gguf.env")).unwrap();
    assert!(env.contains("RUNNER_QWEN4_CTX_CAP=1048576"));
    assert!(!env.contains("RUNNER_INKLING2_CUDA"));
    for (name, field, bad) in [
        ("other", "/model/architecture", json!("qwen3")),
        ("short", "/context/trained", json!(4096)),
        ("clamped", "/context/effective", json!(33215)),
        ("unsupported", "/context/cap", Value::Null),
    ] {
        let mut wrong = plan.clone();
        *wrong.pointer_mut(field).unwrap() = bad;
        let model = h.profile(name, json!({"fit":wrong}), server.clone());
        let err = s.fit_preview_until(&ask(json!({"profile_id":name})), &|| false).unwrap_err();
        assert_eq!(err.code, Code::OptionUnavailable);
        assert!(words_of(&model).is_empty());
    }
    assert!(s.fit_preview_until(&ask(json!({"path":path, "context":"auto", "qwen4_extended_context":true})), &|| false).is_err());
}

fn byte_plan(code: &str) -> Value {
    json!({
        "schema_version": "xyntetik.runner.fit.v1",
        "model": {"architecture": "nemochonk", "layers": 40, "sparse": true},
        "context": {"effective": 131072, "trained": 1048576},
        "verdict": {"code":code, "plan":"device", "kv_format":"fp8"},
        "estimate": {"kv_flat_bytes": {"fp8":100}},
        "plans": {"device": {
            "code":code, "kv_format":"fp8", "required_host_bytes":4000, "available_host_bytes":4500,
            "placement":{"backend":"cuda","device":"Test GPU","budget_bytes":1500,
                         "device_bytes":1300,"device_weight_bytes":1100,"headroom_bytes":50,
                         "per_kv_format":null,"experts_on_host":"exps_warm_mlock"}
        }}
    })
}

#[test]
fn byte_placement_preview_and_start_keep_runners_native_cache() {
    let h = Home::new();
    let s = h.supervisor();
    let mut pages = byte_plan("pages");
    pages["plans"]["device"]["placement"]["device_bytes"] = json!(1600);
    let how = json!({"fit":pages, "fit_at":{"131072":byte_plan("fits")}});
    let model = h.profile("hybrid", how, json!({"context":{"mode":"auto"}}));
    let (v, words, _) = preview_then_start(&h, &s, "hybrid", &model);
    assert_eq!(v["chosen"], json!({"tokens":131072,"may_page":false,"kv":null}));
    assert_eq!(v["steps"][1]["auto_takes"], true);
    assert_eq!(v["kv_format"], "fp8");
    assert!(words.ends_with("-c 131072") && !words.contains("--kv"), "{words}");
    let over = h.profile("over", json!({"fit":pages}), json!({"context":{"mode":"auto"}}));
    let v = preview(&s, json!({"path":over}));
    assert_eq!(v["chosen"]["may_page"], true);
    assert_eq!(v["chosen"]["kv"], Value::Null);
    assert_eq!(v["estimated_bars"][0]["short_bytes"], 100);
}

#[cfg(target_os = "macos")]
#[test]
fn the_mac_rechecks_a_placeholder_nemo_cuda_budget_on_cpu() {
    let h = Home::new();
    let model = h.dir.path().join("nemo.gguf");
    file(&h, &model, "test");
    let mut device = byte_plan("fits");
    device["plans"]["device"]["placement"]["budget_bytes"] = json!(16u64 << 30);
    let mut cpu = device.clone();
    cpu["verdict"]["plan"] = json!("host");
    cpu["plans"] = json!({"host":{"required_host_bytes":4000,"available_host_bytes":4500}});
    install_script(
        &h,
        "1.26.0",
        &format!(
            r#"
if [ "$1" = "--version" ]; then echo "runner 1.26.0"; exit 0; fi
case " $* " in
  *" --gpu off "*) echo '{cpu}' ;;
  *) echo '{device}' ;;
esac"#
        ),
    );
    let v = preview(&h.supervisor(), json!({"path":model, "context":131072}));
    assert_eq!(v["fit"]["verdict"]["plan"], "host");
    assert_eq!(v["estimated_bars"][0]["memory"], "unified");
    assert_eq!(v["estimated_bars"].as_array().unwrap().len(), 1);
}

#[test]
fn native_plans_account_for_host_weights_and_shared_memory() {
    use dojo_runner::fit::interpret_fit_v1;
    let report = |raw| interpret_fit_v1(json!({}), "1.26.0".into(), vec![], raw);
    let mut nemo = byte_plan("fits");
    assert_eq!(report(nemo.clone())["answer"], "partial_gpu");
    let place = &mut nemo["plans"]["device"]["placement"];
    place["device"] = json!("NVIDIA GB10");
    place["budget_bytes"] = json!(16u64 << 30);
    let v = report(nemo);
    assert_eq!(v["estimated_bars"].as_array().unwrap().len(), 1);
    assert_eq!(v["estimated_bars"][0]["short_bytes"], 800);

    let mut ink = fit("fits", "q8", 0, 8192);
    ink["model"]["architecture"] = json!("inkling2_loop");
    ink["detail"] = json!({"inkling2_loop":{"device":{"placed":"experts_on_host","device_weight_bytes":1000,
        "non_weight_bytes":100,"host_weight_bytes":200,"ladder_bytes":300}}});
    ink["plans"]["device"] = json!({"placement":{"budget_bytes":1500,"backend":"cuda"}});
    let cuda = report(ink.clone());
    assert_eq!(cuda["estimated_bars"][1]["memory"], "host_ram");
    assert_eq!(cuda["estimated_bars"][1]["parts"][0]["bytes"], 500);
    ink["plans"]["device"]["placement"]["backend"] = json!("metal");
    ink["machine"]["available_ram_bytes"] = json!(1500);
    let metal = report(ink);
    assert_eq!(metal["estimated_bars"].as_array().unwrap().len(), 1);
    assert_eq!(metal["estimated_bars"][0]["memory"], "unified");
    assert_eq!(metal["estimated_bars"][0]["short_bytes"], 100);
}

#[test]
fn inkling_budget_and_usage_include_the_same_buffers_once() {
    use dojo_runner::fit::interpret_fit_v1;
    for backend in ["metal", "cuda"] {
        let mut ink = fit("fits", "q8", 0, 8192);
        ink["model"]["architecture"] = json!("inkling2_loop");
        ink["detail"] = json!({"inkling2_loop":{"device":{"placed":"all_weights","device_weight_bytes":1000,
            "non_weight_bytes":200,"host_weight_bytes":50,"buffer_bytes":100,"kept_bytes":20,"reserve_bytes":1200}}});
        // 1,200 allowed for the GPU, 100 already held. The host can cover the 50 on top.
        ink["plans"]["device"] = json!({"placement":{"budget_bytes":1100,"backend":backend}});
        let report = interpret_fit_v1(json!({}), "1.26.0".into(), vec![], ink);
        let bar = &report["estimated_bars"][0];
        assert_eq!(bar["budget_bytes"], if backend == "metal" { 1250 } else { 1200 });
        assert!(bar["short_bytes"].is_null());
        assert_eq!(bar["parts"][1], json!({"code":"cache_and_buffers","bytes":180}));
        assert_eq!(bar["parts"][2], json!({"code":"headroom","bytes":20}));
    }
}

#[test]
fn byte_placement_counts_device_and_host_separately_and_checks_budgets() {
    use dojo_runner::fit::{fits_at, interpret_fit_v1};
    let mut raw = byte_plan("fits");
    let v = interpret_fit_v1(json!({}), "1.26.0".into(), vec![], raw.clone());
    let bars = &v["estimated_bars"];
    assert_eq!(bars[0]["memory"], "vram");
    assert_eq!(
        bars[0]["parts"],
        json!([{"code":"weights","bytes":1100},{"code":"cache_and_buffers","bytes":150},{"code":"headroom","bytes":50}])
    );
    assert_eq!(bars[1]["memory"], "host_ram");
    assert_eq!(bars[1]["parts"][0]["bytes"], 4000);
    assert!(v["gpu_layers"].is_null());
    assert_eq!(fits_at(&raw, None), Some(None));
    assert_eq!(fits_at(&raw, Some("q8")), None);
    assert_eq!(fits_at(&byte_plan("pages"), None), None);
    raw["plans"]["device"]["placement"]["device_weight_bytes"] = Value::Null;
    let totals = interpret_fit_v1(json!({}), "1.26.0".into(), vec![], raw.clone());
    assert_eq!(totals["estimated_bars"][0]["parts"], json!([{"code":"device_total","bytes":1300}]));
    assert_eq!(totals["estimated_bars"][1]["memory"], "host_ram");
    raw["plans"]["device"]["available_host_bytes"] = json!(3999);
    assert_eq!(fits_at(&raw, None), None);
    raw["plans"]["device"]["available_host_bytes"] = json!(4000);
    raw["plans"]["device"]["placement"]["budget_bytes"] = json!(1299);
    assert_eq!(fits_at(&raw, None), None);
    raw["plans"]["device"]["placement"]["device_bytes"] = Value::Null;
    assert_eq!(fits_at(&raw, None), None);
}

#[test]
fn an_unverified_qwen_route_cannot_be_chosen_or_started() {
    let h = Home::new();
    let mut raw = fit("fits", "f16", 40, 8192);
    raw["model"]["architecture"] = json!("qwen4exp");
    raw["gates"] = json!([{"code":"qwen4_unverified","message":"unverified geometry"}]);
    assert_eq!(dojo_runner::fit::fits_at(&raw, None), None);
    let path = h.profile("gated", json!({"fit":raw}), json!({"context":{"mode":"auto"}}));
    let s = h.supervisor();
    let p = preview(&s, json!({"path":path}));
    assert_eq!(p["answer"], "incomplete");
    assert_eq!(p["missing"][0]["message"], "unverified geometry");
    let op = done(&s, &s.start("gated", Some("gated"), None, dojo_runner::contract::StartedBy::Cli).unwrap());
    assert_eq!(op.error.unwrap().code, Code::OptionUnavailable);
    assert!(words_of(&path).is_empty());
}

#[test]
fn an_explicit_cache_uses_its_own_measured_split() {
    let h = Home::new();
    let mut raw = fit("fits", "f16", 12, 32768);
    raw["context"]["effective"] = json!(32768);
    raw["plans"]["device"]["placement"]["budget_bytes"] = json!(1500);
    raw["plans"]["device"]["placement"]["per_kv_format"]["q8"] =
        json!({"gpu_layers":18,"layers":40,"host_bytes":3500,"device_bytes":1400,"device_weight_bytes":1200});
    h.profile("mixed", json!({"fit":raw}), json!({"context":{"mode":"auto"},"kv":"q8"}));
    let s = h.supervisor();
    let v = preview(&s, json!({"profile_id":"mixed"}));
    assert_eq!(v["chosen"], json!({"tokens":32768,"kv":null,"may_page":false}));
    assert_eq!(v["gpu_layers"], 18);
    assert_eq!(v["kv_format"], "q8");
}

#[test]
fn auto_prefers_full_layers_but_can_use_a_measured_split_without_paging() {
    let h = Home::new();
    let s = h.supervisor();
    let mut split = fit("fits_with_kv", "q8", 18, 65536);
    split["context"]["effective"] = json!(32768);
    split["plans"]["device"]["placement"]["budget_bytes"] = json!(1500);
    split["plans"]["device"]["placement"]["per_kv_format"]["q8"] =
        json!({"gpu_layers":18,"layers":40,"host_bytes":3500,"device_bytes":1400,"device_weight_bytes":1200});
    let mut short = split.clone();
    short["plans"]["device"]["available_host_bytes"] = json!(3400);
    short["context"]["effective"] = json!(65536);
    let params = json!({"context":{"mode":"auto"}});
    let model = h.profile("mixed", json!({"fit":short,"fit_at":{"32768":split}}), params.clone());
    let (answer, words, _) = preview_then_start(&h, &s, "mixed", &model);
    assert_eq!(answer["chosen"], json!({"tokens":32768,"kv":"q8","may_page":false}));
    assert_eq!(answer["answer"], "partial_gpu");
    assert_eq!(answer["steps"][1]["auto_takes"], true);
    assert_eq!(answer["steps"][1]["answer"], "partial_gpu");
    assert!(words.ends_with("-c 32768 --kv q8"), "{words}");
    let m = h.profile("prefer", json!({"fit":short,"fit_at":{"32768":split,"8192":fit("fits","f16",40,65536)}}), params.clone());
    let answer = preview(&s, json!({"path":m}));
    assert_eq!(answer["chosen"]["tokens"], 8192);
    assert_eq!(answer["steps"][1]["auto_takes"], false);
    let m = h.profile("short", json!({"fit":short}), params);
    assert_eq!(preview(&s, json!({"path":m}))["chosen"]["may_page"], true);
}

#[test]
fn metal_auto_accepts_mixed_graphs_and_counts_unified_memory_once() {
    use dojo_runner::fit::{fits_at, interpret_fit_v1};
    let report = |raw| interpret_fit_v1(json!({}), "1.27.0".into(), vec![], raw);
    let mut raw = byte_plan("fits");
    raw["plans"]["device"]["placement"]["backend"] = json!("metal");
    let v = report(raw.clone());
    let bars = v["estimated_bars"].as_array().unwrap();
    assert_eq!(bars.len(), 1);
    assert_eq!(bars[0]["memory"], "unified");
    // On Metal, NemoChonk's 4000 host bytes already include 1300 device bytes.
    assert_eq!(bars[0]["budget_bytes"], 4500);
    assert_eq!(bars[0]["parts"].as_array().unwrap().iter().map(|p| p["bytes"].as_u64().unwrap()).sum::<u64>(), 4000);

    raw["model"]["architecture"] = json!("qwen4exp");
    raw["verdict"]["kv_format"] = json!("f16");
    raw["plans"]["device"]["kv_format"] = json!("f16");
    raw["plans"]["device"]["placement"] =
        json!({"backend":"metal","memory":"unified","mode":"mixed","per_kv_format":null,"budget_bytes":5000});
    assert_eq!(fits_at(&raw, None), Some(None));
    let v = report(raw.clone());
    assert_eq!(v["estimated_bars"][0]["memory"], "unified");
    assert_eq!(v["estimated_bars"][0]["parts"][0]["bytes"], 4000);
    assert!(v["gpu_layers"].is_null());
    // Missing layer counts used to send every preset to the 16K paging fallback.
    let h = Home::new();
    let how = json!({"fit":fit("does_not_fit", "f16", 0, 1048576), "fit_at":{"131072":raw}});
    let path = h.profile("mixed", how, json!({"context":{"mode":"auto"}}));
    let (preview, words, _) = preview_then_start(&h, &h.supervisor(), "mixed", &path);
    assert_eq!(preview["chosen"], json!({"tokens":131072,"may_page":false,"kv":null}));
    assert!(words.ends_with("-c 131072"), "{words}");
    raw["plans"]["device"]["required_host_bytes"] = json!(5000);
    assert_eq!(fits_at(&raw, None), None);
    raw["plans"]["device"]["required_host_bytes"] = json!(4000);
    raw["plans"]["device"]["placement"]["backend"] = json!("cuda");
    assert_eq!(fits_at(&raw, None), None);
}

#[test]
fn metal_partial_auto_uses_the_shared_budget_without_a_second_vram_pool() {
    let h = Home::new();
    let mut raw = fit("fits", "f16", 6, 32768);
    raw["context"]["effective"] = json!(32768);
    raw["plans"]["device"] = json!({"required_host_bytes":3500,"available_host_bytes":4000,
        "placement":{"backend":"metal","mode":"partial","memory":"unified","budget_bytes":1500,
        "per_kv_format":{"f16":{"gpu_layers":6,"layers":40,"host_bytes":3500,"device_bytes":null}}}});
    h.profile("split", json!({"fit":raw}), json!({"context":{"mode":"auto"}}));
    let v = preview(&h.supervisor(), json!({"profile_id":"split"}));
    assert_eq!(v["chosen"], json!({"tokens":32768,"kv":null,"may_page":false}));
    assert_eq!(v["answer"], "partial_gpu");
    assert_eq!(v["estimated_bars"][0]["parts"][0]["bytes"], 3500);
}
