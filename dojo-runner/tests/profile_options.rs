//! `profile.options`: which options the selected Runner and the model offer a saved profile or a draft of one,
//! and what a start of it would be refused for, from one fit. It starts nothing and writes nothing.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::fit::OptionsAsk;
use serde_json::{Value, json};

/// A mixture-of-experts model with one predictor block, on a computer with a GPU, as Runner 1.26.0's fit says it.
fn moe_fit() -> Value {
    json!({"schema_version": "xyntetik.runner.fit.v1",
        "model": {"architecture": "qwen35moe", "layers": 40, "experts": 256, "experts_used": 8, "sparse": true, "nextn_blocks_declared": 1},
        "context": {"requested": null, "effective": 32768, "trained": 262144},
        "estimate": {"weights_bytes": 20_000_000_000_u64, "kv_flat_bytes": {"f16": 4_000_000_000_u64, "q8": 2_000_000_000_u64, "k8v4": null, "fp4": 1_000_000_000_u64}},
        "machine": {"available_ram_bytes": 64_000_000_000_u64, "gpu": "Test GPU"},
        "verdict": {"code": "fits", "plan": "device", "kv_format": "f16"},
        "plans": {"device": {"placement": {"per_kv_format": {"f16": {"gpu_layers": 30, "layers": 40}}}}},
        "gates": [], "notes": []})
}

fn saved(id: &str) -> OptionsAsk {
    OptionsAsk { profile_id: Some(id.into()), profile: None }
}

fn draft(doc: Value) -> OptionsAsk {
    OptionsAsk { profile_id: None, profile: Some(doc) }
}

fn field<'a>(v: &'a Value, name: &str) -> &'a Value {
    v["fields"].as_array().unwrap().iter().find(|f| f["field"] == name).unwrap_or_else(|| panic!("no {name} in {v}"))
}

/// The whole answer for one profile, as the editor reads it: every field in the editor's order, the choices of
/// those that have a list, and nothing a start would refuse.
const GOLDEN: &str = r#"{"fields":[{"available":"yes","choices":null,"field":"model.path","reason":null},{"available":"yes","choices":[{"available":"yes","reason":null,"value":"fixed"},{"available":"yes","reason":null,"value":"auto"}],"field":"server.context","reason":null},{"available":"yes","choices":[{"available":"yes","reason":null,"value":"auto"},{"available":"yes","reason":null,"value":"f16"},{"available":"yes","reason":null,"value":"q8"},{"available":"no","reason":"Runner has no k8v4 cache for this model","value":"k8v4"},{"available":"yes","reason":null,"value":"fp4"}],"field":"server.kv","reason":null},{"available":"yes","choices":null,"field":"server.slots","reason":null},{"available":"no","choices":null,"field":"server.idle_unload_s","reason":"works with one slot only"},{"available":"yes","choices":[{"available":"yes","reason":null,"value":"auto"},{"available":"yes","reason":null,"value":"off"},{"available":"yes","reason":null,"value":"layers"}],"field":"server.gpu","reason":null},{"available":"yes","choices":[{"available":"yes","reason":null,"value":"all"},{"available":"yes","reason":null,"value":"auto"},{"available":"yes","reason":null,"value":"layers"}],"field":"server.cpu_moe","reason":null},{"available":"unknown","choices":null,"field":"server.lora","reason":"Runner checks an adapter against the model when it loads it, and refuses the load if it does not match"},{"available":"no","choices":null,"field":"server.adapters","reason":"Runner applies them on the CPU only: set gpu to off"},{"available":"yes","choices":[{"available":"unknown","reason":"Runner checks a draft model when it loads it, and goes on without it when it does not match","value":"model"},{"available":"yes","reason":null,"value":"mtp"},{"available":"no","reason":"the model carries a predictor block of its own: the source is mtp","value":"mtp_file"},{"available":"yes","reason":null,"value":"lookup"}],"field":"server.draft","reason":null},{"available":"yes","choices":null,"field":"server.reasoning","reason":null},{"available":"no","choices":null,"field":"server.inkling2_cuda","reason":"Runner reads RUNNER_INKLING2_CUDA for Inkling 2 Mini only, and this model is qwen35moe"},{"available":"no","choices":null,"field":"server.qwen4_extended_context","reason":"Requires Qwen4 sparse attention"},{"available":"yes","choices":null,"field":"limits.reserve_vram_pct","reason":null},{"available":"yes","choices":null,"field":"limits.reserve_ram_pct","reason":null},{"available":"yes","choices":null,"field":"limits.vram_priority","reason":null},{"available":"yes","choices":null,"field":"trust.require_signed","reason":"needs trust.public_key"},{"available":"yes","choices":null,"field":"trust.public_key","reason":null},{"available":"yes","choices":null,"field":"trust.bundle","reason":"needs trust.public_key"},{"available":"unknown","choices":null,"field":"request_defaults.enable_thinking","reason":"sent by the harness with each request, if it sends it; Runner takes or refuses it then"},{"available":"unknown","choices":null,"field":"request_defaults.preserve_thinking","reason":"sent by the harness with each request, if it sends it; Runner takes or refuses it then"},{"available":"unknown","choices":[{"available":"unknown","reason":null,"value":"none"},{"available":"unknown","reason":null,"value":"minimal"},{"available":"unknown","reason":null,"value":"low"},{"available":"unknown","reason":null,"value":"medium"},{"available":"unknown","reason":null,"value":"high"},{"available":"unknown","reason":null,"value":"xhigh"},{"available":"unknown","reason":null,"value":"max"},{"available":"unknown","reason":null,"value":"off"}],"field":"request_defaults.reasoning_effort","reason":"sent by the harness with each request, if it sends it; Runner takes or refuses it then"},{"available":"unknown","choices":null,"field":"request_defaults.confirm_below","reason":"sent by the harness with each request, if it sends it; Runner takes or refuses it then"}],"fit_answer":"partial_gpu","model":{"architecture":"qwen35moe","experts":256,"layers":40,"nextn_blocks_declared":1,"trained_context":262144},"problems":[],"profile_id":"coder","revision":0,"runner_version":"1.25.1"}"#;

#[test]
fn a_saved_profiles_options_are_this_whole_answer() {
    let h = Home::new();
    h.profile(
        "coder",
        json!({"fit": moe_fit()}),
        json!({"context": {"mode": "auto"}, "slots": 2, "cpu_moe": "auto", "draft": {"source": "mtp"}}),
    );
    let s = h.supervisor();
    let v = s.profile_options(saved("coder")).unwrap();
    assert_eq!(v, serde_json::from_str::<Value>(GOLDEN).unwrap(), "{v}");
}

/// A draft is judged as a save would read it, and is not written: the problems are what its start would be
/// refused for.
#[test]
fn a_draft_is_judged_and_never_written() {
    let h = Home::new();
    let model = h.profile("coder", json!({"fit": moe_fit()}), json!({}));
    let s = h.supervisor();
    let doc = json!({"schema": "dojo.runner.profile.v1", "profile_id": "trial", "model": {"path": model},
        "server": {"inkling2_cuda": true, "draft": {"source": "mtp_file", "path": "/heads/h.gguf"}}, "limits": {"reserve_ram_pct": 10}});
    let v = s.profile_options(draft(doc)).unwrap();
    assert_eq!((&v["profile_id"], &v["revision"]), (&json!("trial"), &Value::Null));
    let fields: Vec<&Value> = v["problems"].as_array().unwrap().iter().map(|p| &p["field"]).collect();
    assert_eq!(fields, [&json!("server.inkling2_cuda"), &json!("server.draft")], "{v}");
    assert!(v["problems"].as_array().unwrap().iter().all(|p| p["code"] == "option_unavailable"));
    assert_eq!(field(&v, "server.draft")["choices"][2]["available"], json!("no"));
    assert!(!h.paths.profiles().join("trial.json").exists(), "a draft is not saved");
    let listed = s.profile_request(dojo_runner::profiles::Request::List {}).unwrap();
    assert_eq!(listed["profiles"].as_array().unwrap().len(), 1, "{listed}");
    // A start of the same, saved, is refused for the first of them.
    let mut saved_doc = s.profile_request(dojo_runner::profiles::Request::Get { profile_id: "coder".into() }).unwrap();
    saved_doc["server"]["inkling2_cuda"] = json!(true);
    s.profile_request(dojo_runner::profiles::Request::Save { profile: saved_doc, base_revision: Some(0) }).unwrap();
    let op = done(&s, &s.start("coder", Some("coder"), None, StartedBy::Cli).unwrap());
    let e = op.error.expect("refused");
    assert_eq!((e.code, &e.details["field"]), (Code::OptionUnavailable, &json!("server.inkling2_cuda")));
    assert_eq!(
        s.profile_options(saved("coder")).unwrap()["problems"][0]["reason"].as_str(),
        Some(e.message.trim_start_matches("server.inkling2_cuda: "))
    );
}

/// What cannot be judged is unknown, with why; and what stops a start before any question is said as the start
/// says it.
#[test]
fn what_cannot_be_judged_is_unknown_and_a_missing_file_or_runner_is_the_problem() {
    let h = Home::new();
    let s = h.supervisor();
    let gone = h.dir.path().join("gone.gguf");
    let doc = json!({"schema": "dojo.runner.profile.v1", "profile_id": "gone", "model": {"path": gone}, "server": {"cpu_moe": "all"}});
    let v = s.profile_options(draft(doc.clone())).unwrap();
    assert_eq!(field(&v, "model.path")["available"], json!("no"));
    let moe = field(&v, "server.cpu_moe");
    assert_eq!(moe["available"], json!("unknown"));
    assert!(moe["reason"].as_str().unwrap().contains("there is no model file at"), "{moe}");
    assert_eq!(
        v["problems"],
        json!([{"field": "model.path", "code": "model_not_found", "reason": format!("there is no model file at {}", gone.display())}])
    );
    assert!(v["model"].is_null() && v["fit_answer"].is_null());
    // A Runner that is too old for the profile.
    let mut old = doc;
    old["min_runner"] = json!("9.0.0");
    let v = s.profile_options(draft(old)).unwrap();
    assert_eq!((&v["problems"][0]["field"], &v["problems"][0]["code"]), (&json!("min_runner"), &json!("runner_too_old")), "{v}");
    assert_eq!(v["runner_version"], json!("1.25.1"));
}

#[test]
fn it_takes_a_saved_profile_or_a_draft_and_nothing_else() {
    let h = Home::new();
    let model = h.profile("coder", json!({"fit": moe_fit()}), json!({}));
    let s = h.supervisor();
    let both = OptionsAsk { profile_id: Some("coder".into()), profile: Some(json!({})) };
    assert_eq!(s.profile_options(both).unwrap_err().code, Code::InvalidRequest);
    assert_eq!(s.profile_options(OptionsAsk { profile_id: None, profile: None }).unwrap_err().code, Code::InvalidRequest);
    assert_eq!(s.profile_options(saved("nobody")).unwrap_err().code, Code::NotFound);
    let nameless = json!({"schema": "dojo.runner.profile.v1", "model": {"path": model}});
    assert_eq!(s.profile_options(draft(nameless)).unwrap_err().details["field"], json!("profile_id"));
    let wrong = json!({"schema": "dojo.runner.profile.v1", "profile_id": "x", "model": {"path": model}, "server": {"slots": 99}});
    let e = s.profile_options(draft(wrong)).unwrap_err();
    assert_eq!((e.code, &e.details["field"]), (Code::ProfileInvalid, &json!("server.slots")));
}

#[test]
fn inkling_device_plan_without_a_gpu_name_enables_expert_placement_only_when_selected() {
    let h = Home::new();
    let s = h.supervisor();
    for (backend, plan, expected) in [("metal", "device", "yes"), ("cuda", "device", "yes"), ("metal", "host", "no")] {
        let mut raw = moe_fit();
        raw["model"]["architecture"] = json!("inkling2_loop");
        raw["machine"]["gpu"] = Value::Null;
        raw["verdict"]["plan"] = json!(plan);
        raw["plans"]["device"]["placement"] = json!({"backend": backend, "device": null, "per_kv_format": null});
        let id = format!("{backend}-{plan}");
        h.profile(&id, json!({"fit": raw}), json!({"cpu_moe":"all"}));
        let v = s.profile_options(saved(&id)).unwrap();
        assert_eq!(field(&v, "server.cpu_moe")["available"], expected, "{id}");
        assert_eq!(v["problems"].as_array().unwrap().is_empty(), expected == "yes", "{id}");
    }
}
