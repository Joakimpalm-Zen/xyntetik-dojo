//! What a start asks the Runner it is about to run before it claims a port: the context of an automatic one, and
//! whether the fields that Runner would do without in silence can be kept. With the stand-in Runner answering
//! `--info fit --format json` as Runner 1.26.0 writes it.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::supervisor::Supervisor;
use serde_json::{Value, json};
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

/// A fit object of Runner 1.26.0's shape: the architecture, the layers on the card for the format named, and
/// the verdict.
fn fit(arch: &str, verdict: &str, kv: &str, on_card: i64, trained: i64) -> Value {
    json!({"schema_version": "xyntetik.runner.fit.v1",
        "model": {"architecture": arch, "layers": 40, "experts": 0, "experts_used": 0, "sparse": false, "nextn_blocks_declared": 0},
        "context": {"requested": null, "effective": 4096, "trained": trained},
        "machine": {"available_ram_bytes": 64_000_000_000_u64, "gpu": "Test GPU"},
        "verdict": {"code": verdict, "plan": "device", "kv_format": kv},
        "plans": {"device": {"placement": {"per_kv_format": {kv: {"gpu_layers": on_card, "layers": 40}}}}},
        "gates": [], "notes": []})
}

/// What the stand-in Runner was given at its start, or nothing when it never started.
fn given(m: &Path) -> String {
    std::fs::read_to_string(format!("{}.env", m.display())).unwrap_or_default()
}

fn words_of(m: &Path) -> String {
    given(m).lines().find_map(|l| l.strip_prefix("(args: ").map(|w| w.trim_end_matches(')').to_string())).unwrap_or_default()
}

fn listed(s: &Arc<Supervisor>, name: &str) -> Value {
    serde_json::to_value(instance(s, name)).unwrap()
}

fn start(s: &Arc<Supervisor>, name: &str) -> Operation {
    done(s, &s.start(name, Some(name), None, StartedBy::Cli).unwrap())
}

#[test]
fn an_automatic_context_takes_the_first_size_that_fits_whole_on_the_card() {
    let h = Home::new();
    // 262144 is above the trained context and is not judged; the trained 200000 and 131072 leave layers on the CPU;
    // 65536 fits with q8.
    let how = json!({"fit_at": {
        "262144": fit("qwen3", "fits", "f16", 40, 200_000),
        "200000": fit("qwen3", "fits", "f16", 20, 200_000),
        "131072": fit("qwen3", "fits", "f16", 30, 200_000),
        "65536": fit("qwen3", "fits_with_kv", "q8", 40, 200_000),
        "32768": fit("qwen3", "fits", "f16", 40, 200_000),
    }});
    let model = h.profile("main", how, json!({"context": {"mode": "auto"}, "kv": "auto"}));
    let s = h.supervisor();
    assert_eq!(start(&s, "main").phase, Phase::Done);
    let w = words_of(&model);
    assert!(w.ends_with(&format!("-m {} -c 65536 --kv q8", model.display())), "{w}");
    let v = listed(&s, "main");
    assert_eq!(
        (&v["asked"]["context"], &v["asked"]["context_mode"], &v["asked"]["kv"]),
        (&json!(65536), &json!("auto"), &json!("q8")),
        "{v}"
    );
    assert!(!v["warnings"].as_array().unwrap().iter().any(|w| w == "context_may_page"));
    assert_eq!(v["effective"]["context"], json!(65536), "what Runner reports: no difference to show");
}

#[test]
fn when_nothing_fits_the_smallest_size_is_taken_and_said_to_page() {
    let h = Home::new();
    let pages = fit("qwen3", "pages", "fp4", 10, 262_144);
    let how = json!({"fit": pages});
    // Runner's choice of format: q8 is asked for.
    let model = h.profile("main", how.clone(), json!({"context": {"mode": "auto"}}));
    let s = h.supervisor();
    assert_eq!(start(&s, "main").phase, Phase::Done);
    assert!(words_of(&model).ends_with("-c 16384 --kv q8"), "{}", words_of(&model));
    let v = listed(&s, "main");
    assert!(v["warnings"].as_array().unwrap().iter().any(|w| w == "context_may_page"), "{v}");
    assert_eq!(v["asked"]["kv"], json!("q8"));
    // A format the profile names is kept.
    let other = h.profile("named", how, json!({"context": {"mode": "auto"}, "kv": "k8v4"}));
    assert_eq!(start(&s, "named").phase, Phase::Done);
    assert!(words_of(&other).ends_with("-c 16384 --kv k8v4"), "{}", words_of(&other));
    // A format larger than the one that fits does not fit.
    let big = h.profile(
        "big",
        json!({"fit": fit("qwen3", "fits_with_kv", "q8", 40, 262_144)}),
        json!({"context": {"mode": "auto"}, "kv": "f16"}),
    );
    assert_eq!(start(&s, "big").phase, Phase::Done);
    assert!(words_of(&big).ends_with("-c 16384 --kv f16"), "{}", words_of(&big));
    assert!(listed(&s, "big")["warnings"].as_array().unwrap().iter().any(|w| w == "context_may_page"));
}

#[test]
fn a_trained_context_below_every_size_is_the_one_asked() {
    let h = Home::new();
    let how = json!({"fit_at": {"262144": fit("qwen3", "pages", "f16", 40, 8192), "8192": fit("qwen3", "fits", "f16", 40, 8192)}});
    let model = h.profile("main", how, json!({"context": {"mode": "auto"}}));
    let s = h.supervisor();
    assert_eq!(start(&s, "main").phase, Phase::Done);
    assert!(words_of(&model).ends_with("-c 8192"), "{}", words_of(&model));
    assert!(listed(&s, "main")["warnings"].as_array().unwrap().iter().all(|w| w != "context_may_page"));
}

/// Each field that Runner would do without in silence, on a model or a computer without a use for it, is refused
/// before Runner starts, by its name.
#[test]
fn a_field_the_model_has_no_use_for_is_refused_by_name_before_runner_starts() {
    let h = Home::new();
    let dense = fit("qwen3", "fits", "f16", 40, 32768);
    let mut moe = dense.clone();
    moe["model"]["experts"] = json!(128);
    moe["model"]["sparse"] = json!(true);
    let mut nemo = moe.clone();
    nemo["model"]["architecture"] = json!("nemochonk");
    nemo["model"]["nextn_blocks_declared"] = json!(1);
    let mut no_gpu = moe.clone();
    no_gpu["machine"]["gpu"] = Value::Null;
    let mut split = dense.clone();
    split["model"]["nextn_blocks_declared"] = json!(1);
    split["gates"] = json!([{"code": "mtp_partial_split", "message": "the MTP head needs the whole trunk on the device"}]);
    let mut inkling = moe.clone();
    inkling["model"]["architecture"] = json!("inkling2_loop");
    let s = h.supervisor();
    for (name, fit, server, limits, field, says) in [
        (
            "cuda",
            dense.clone(),
            json!({"inkling2_cuda": true}),
            json!({}),
            "server.inkling2_cuda",
            "Inkling 2 Mini only, and this model is qwen3",
        ),
        ("dense", dense.clone(), json!({"cpu_moe": "all"}), json!({}), "server.cpu_moe", "no expert banks"),
        ("nemo", nemo.clone(), json!({"cpu_moe": 4}), json!({}), "server.cpu_moe", "does not read --cpu-moe"),
        ("nogpu", no_gpu, json!({"cpu_moe": "auto"}), json!({}), "server.cpu_moe", "sees no GPU"),
        ("nohead", dense.clone(), json!({"draft": {"source": "mtp"}}), json!({}), "server.draft", "this one declares 0"),
        ("split", split, json!({"draft": {"source": "mtp"}}), json!({}), "server.draft", "the whole trunk on the device"),
        (
            "own",
            nemo.clone(),
            json!({"draft": {"source": "mtp_file", "path": "/heads/h.gguf"}}),
            json!({}),
            "server.draft",
            "for nemochonk",
        ),
        ("ram", inkling, json!({}), json!({"reserve_ram_pct": 20}), "limits.reserve_ram_pct", "no RAM reserve to Inkling 2 Mini"),
    ] {
        let model = h.profile(name, json!({"fit": fit}), server);
        let file = h.paths.profiles().join(format!("{name}.json"));
        let mut doc: Value = serde_json::from_str(&std::fs::read_to_string(&file).unwrap()).unwrap();
        doc["limits"] = limits;
        std::fs::write(&file, doc.to_string()).unwrap();
        let e = s.start(name, Some(name), None, StartedBy::Cli).map(|op| done(&s, &op));
        let error = match e {
            Ok(op) => op.error.unwrap_or_else(|| panic!("{name} started")),
            Err(e) => e,
        };
        assert_eq!((error.code, &error.details["field"]), (Code::OptionUnavailable, &json!(field)), "{name}: {}", error.message);
        assert!(error.message.contains(says), "{name}: {}", error.message);
        assert!(given(&model).is_empty(), "{name}: Runner was started");
    }
    // NemoChonk's one predictor block drafts: it is the head Runner binds for `mtp`.
    let model = h.profile("nemohead", json!({"fit": nemo}), json!({"draft": {"source": "mtp"}}));
    assert_eq!(start(&s, "nemohead").phase, Phase::Done);
    assert!(words_of(&model).ends_with("--draft mtp"), "{}", words_of(&model));
    // Expert banks of a mixture on a computer with a GPU: kept.
    let model = h.profile("experts", json!({"fit": moe}), json!({"cpu_moe": "auto"}));
    assert_eq!(start(&s, "experts").phase, Phase::Done);
    assert!(words_of(&model).ends_with("--cpu-moe auto"), "{}", words_of(&model));
}

#[test]
fn a_start_that_cannot_ask_is_refused_and_one_that_needs_no_question_asks_none() {
    let h = Home::new();
    // The stand-in writes no fit object without one.
    let model = h.profile("main", json!({}), json!({"context": {"mode": "auto"}}));
    let plain = h.profile("plain", json!({}), json!({"kv": "q8", "slots": 2}));
    let s = h.supervisor();
    let op = start(&s, "main");
    let e = op.error.expect("refused");
    assert_eq!((e.code, &e.details["field"]), (Code::OptionUnavailable, &json!("server.context")), "{}", e.message);
    assert!(e.message.contains("could not be checked with Runner 1.25.1"), "{}", e.message);
    assert!(given(&model).is_empty());
    assert_eq!(start(&s, "plain").phase, Phase::Done, "nothing to ask: no fit, as before");
    assert!(!given(&plain).is_empty());
}

#[test]
fn a_cancelled_start_ends_its_questions() {
    let h = Home::new();
    let model =
        h.profile("main", json!({"fit": fit("qwen3", "pages", "f16", 10, 262_144), "fit_ms": 1500}), json!({"context": {"mode": "auto"}}));
    let s = h.supervisor();
    let op = s.start("main", Some("main"), None, StartedBy::Cli).unwrap();
    std::thread::sleep(Duration::from_millis(500));
    let cancelled_at = std::time::Instant::now();
    s.cancel(&op.operation_id).unwrap();
    let ended = done(&s, &op);
    assert_eq!(ended.error.map(|e| e.code), Some(Code::Cancelled), "{:?}", ended.phase);
    // The question that ran ends by itself, and no other is asked: five of them would take 7.5 s.
    let took = cancelled_at.elapsed();
    assert!(took < Duration::from_millis(3000), "the start went on asking for {took:?}");
    std::thread::sleep(Duration::from_millis(2000));
    assert!(given(&model).is_empty());
    assert!(instance(&s, "main").pid.is_none());
}

/// A fit that does not answer is ended by the cancel of its start, at once: not when it answers, and not when its
/// time is up.
#[test]
fn a_cancel_ends_a_fit_that_does_not_answer() {
    let h = Home::new();
    let model = h.profile(
        "main",
        json!({"fit": fit("qwen3", "fits", "f16", 40, 262_144), "fit_ms": 120_000}),
        json!({"context": {"mode": "auto"}}),
    );
    let s = h.supervisor();
    let me = std::process::id().to_string();
    let path = model.display().to_string();
    let asking = || children(&me).into_iter().filter(|(_, c)| c.contains("--info fit") && c.contains(&path)).count();
    let op = s.start("main", Some("main"), None, StartedBy::Cli).unwrap();
    until("the fit is asked", Duration::from_secs(10), || asking() == 1);
    let cancelled_at = std::time::Instant::now();
    s.cancel(&op.operation_id).unwrap();
    let ended = done(&s, &op);
    let took = cancelled_at.elapsed();
    assert_eq!(ended.error.map(|e| e.code), Some(Code::Cancelled), "{:?}", ended.phase);
    assert!(took < Duration::from_secs(2), "the start waited {took:?} for a fit that does not answer");
    assert_eq!(asking(), 0, "the fit's Runner is still there");
    assert!(given(&model).is_empty());
}

#[test]
fn preview_and_options_use_the_context_and_cache_of_an_automatic_start() {
    let h = Home::new();
    // The trained context, between two presets, is asked after the largest and fits with q8.
    let mut chosen = fit("qwen3", "fits_with_kv", "q8", 40, 40960);
    chosen["context"]["effective"] = json!(40960);
    chosen["context"]["requested"] = json!(40960);
    let how = json!({
        "fit": fit("qwen3", "fits", "f16", 40, 40960),
        "fit_at": {
            "262144": fit("qwen3", "pages", "f16", 40, 40960),
            "40960": chosen
        }
    });
    let model = h.profile("small", how, json!({"context": {"mode": "auto"}, "kv": "auto"}));
    let s = h.supervisor();
    let preview = s.fit_check("small").unwrap();
    assert_eq!(preview["context"], 40960);
    assert_eq!(preview["question"]["context"], 40960);
    assert_eq!(preview["question"]["context_mode"], "auto");
    assert_eq!(preview["kv_format"], "q8");
    assert_eq!(preview["question"]["kv"], "q8");
    let options = s.profile_options(dojo_runner::fit::OptionsAsk { profile_id: Some("small".into()), profile: None }).unwrap();
    assert_eq!(options["fit_answer"], "fits_with_kv");
    assert!(given(&model).is_empty());
}
