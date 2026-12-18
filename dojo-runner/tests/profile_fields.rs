//! A profile's fields at a start, with the stand-in Runner: each one reaches Runner as its words or its variable,
//! and what Runner has no default for is handed to the harness as asked, never as applied.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::profiles::Request;
use dojo_runner::roles::{Request as Roles, Resolve, Role};
use serde_json::{Value, json};
use std::path::Path;

/// What the stand-in Runner was given at its start: its environment and its words.
fn given(m: &Path) -> String {
    std::fs::read_to_string(format!("{}.env", m.display())).unwrap_or_default()
}

/// A fit as Runner 1.26.0 writes one, for an Inkling 2 Mini file with experts and no predictor block.
pub fn inkling_fit() -> Value {
    json!({"schema_version": "xyntetik.runner.fit.v1",
        "model": {"architecture": "inkling2_loop", "layers": 30, "experts": 64, "experts_used": 8, "sparse": true, "nextn_blocks_declared": 0},
        "context": {"requested": null, "effective": 4096, "trained": 262144},
        "machine": {"available_ram_bytes": 64_000_000_000_u64, "gpu": "Test GPU", "backend": "cuda"},
        "verdict": {"code": "fits", "plan": "device", "kv_format": "f16"},
        "plans": {"device": {"placement": {"per_kv_format": {"f16": {"gpu_layers": 30, "layers": 30}}}}},
        "gates": [], "notes": []})
}

#[test]
fn a_start_gets_every_fields_words_and_variable_and_a_change_of_either_needs_a_restart() {
    let h = Home::new();
    let model = h.profile("main", json!({"fit": inkling_fit()}), json!({}));
    let s = h.supervisor();
    let mut doc = s.profile_request(Request::Get { profile_id: "main".into() }).unwrap();
    doc["server"] = json!({
        "context": {"mode": "fixed", "tokens": 8192}, "inkling2_cuda": true,
        "lora": {"path": "/adapters/style.gguf", "scale": 0.5},
        "draft": {"source": "lookup", "k": 8},
        "reasoning": {"budget_tokens": 2048, "temperature": 0.6, "loop_guard": true},
    });
    doc["limits"] = json!({"reserve_vram_pct": 90, "vram_priority": 10});
    doc["trust"] = json!({"public_key": "/keys/signer.pem"});
    doc["request_defaults"] = json!({"enable_thinking": true, "confirm_below": 0.3});
    s.profile_request(Request::Save { profile: doc, base_revision: Some(0) }).unwrap();

    let i = serving(&s, "main");
    let was = given(&model);
    assert!(was.lines().any(|l| l == "RUNNER_INKLING2_CUDA=1"), "{was}");
    let words = format!(
        "(args: --serve --port {} --parent-pid {} -m {} -c 8192 --reserve vram=90 --draft lookup --draft-k 8 --lora /adapters/style.gguf \
         --lora-scale 0.5 --reasoning-budget 2048 --reasoning-temp 0.6 --vram-priority 10 --model-pubkey /keys/signer.pem --loop-guard)",
        i.port.unwrap(),
        std::process::id(),
        model.display()
    );
    assert!(was.lines().any(|l| l == words), "{was}\nwanted {words}");
    assert!(instance(&s, "main").restart_needed.is_empty());

    // The variable alone is a change of what Runner is started with.
    s.profile_request(Request::Set { profile_id: "main".into(), changes: vec!["server.inkling2_cuda=false".into()] }).unwrap();
    assert_eq!(instance(&s, "main").restart_needed, ["profile"]);
    // What is asked of the harness is not: Runner never gets it.
    s.profile_request(Request::Set { profile_id: "main".into(), changes: vec!["server.inkling2_cuda=true".into()] }).unwrap();
    s.profile_request(Request::Set { profile_id: "main".into(), changes: vec!["request_defaults.enable_thinking=false".into()] }).unwrap();
    assert!(instance(&s, "main").restart_needed.is_empty());
}

#[test]
fn request_defaults_are_handed_out_as_asked_and_resolve_says_what_a_start_would_give() {
    let h = Home::new();
    let model = h.profile("main", json!({}), json!({"kv": "q8"}));
    let s = h.supervisor();
    let plain = s.profile_request(Request::Resolve { profile_id: "main".into() }).unwrap();
    let path = model.to_str().unwrap();
    assert_eq!(
        plain,
        json!({"profile_id": "main", "revision": 0, "args": ["-m", path, "--kv", "q8"], "env_names": [], "context_auto": false,
            "request_defaults": null, "model_present": true})
    );
    s.role_request(Roles::Set { role: Role::Primary, profile_id: Some("main".into()), endpoint_id: None, base_revision: None }).unwrap();
    let resolve = || s.resolve_role(Resolve { base_revision: None, role: Some(Role::Primary), harness: None }, StartedBy::Cli).unwrap();
    let first = resolve();
    assert!(first.get("request_defaults").is_none(), "nothing asked, nothing said: {first}");
    s.operation(first["wait"].as_str().unwrap(), true).unwrap();

    s.profile_request(Request::Set {
        profile_id: "main".into(),
        changes: vec!["request_defaults.preserve_thinking=true".into(), "request_defaults.reasoning_effort=low".into()],
    })
    .unwrap();
    let asked = json!({"enable_thinking": null, "preserve_thinking": true, "reasoning_effort": "low", "confirm_below": null});
    let r = s.profile_request(Request::Resolve { profile_id: "main".into() }).unwrap();
    assert_eq!((&r["request_defaults"], &r["args"]), (&asked, &plain["args"]), "never Runner's words");
    // The running instance was started before: the role hands out what it was started with.
    assert!(resolve().get("request_defaults").is_none());
    let i = instance(&s, "main");
    done(&s, &s.stop(Kind::Restart, "main", true, None).unwrap());
    assert_ne!(instance(&s, "main").pid, i.pid);
    assert_eq!(resolve()["request_defaults"], asked);
}
