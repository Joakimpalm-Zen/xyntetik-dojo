//! What a managed instance's load runs with, and how that differs from what it was started with: with the
//! stand-in Runner answering `/v1/capabilities` and `/v1/runner/provenance` as Runner 1.26.0 does.
mod common;
use common::*;
use dojo_runner::contract::*;
use dojo_runner::supervisor::Supervisor;
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::Duration;

const DIGEST: &str = "abababababababababababababababababababababababababababababababab";

/// What the stand-in answers: Runner 1.26.0's shapes, with fields beside them that must not be kept.
fn shaped(provenance_ms: u64) -> Value {
    json!({
        "caps": {
            "draft": {"requested": true, "active": false, "reason": "the draft model's vocabulary differs"},
            "batching": {"engaged": false, "reason": "the model's attention has no batched path"},
            "sampling": {"preset": "qwen3", "temperature": 0.6, "top_p": 0.95, "top_k": 20, "min_p": 0.0, "repeat_penalty": 1.0},
            "template": "qwen3",
            "secret_field": "sk-secretvalue"
        },
        "provenance": {
            "object": "runner.provenance",
            "build": {"binary_sha256": "x"},
            "model": {"id": "m", "path": "/secret/path/model.gguf", "sha256": null, "sha256_state": "hashing", "size": 1234,
                "signature": {"key": "secret-key"}, "envelope": {"state": "unclassified"}},
            "adapter": {"path": "/secret/adapter.gguf", "sha256": DIGEST, "scale": 1.0, "signature": null},
            "profile": {"device": "Test GPU", "gpu": true, "gpu_layers": 22, "threads": 8, "ctx": 8192, "kv": "q8", "batch": 64, "slots": 2,
                "secret": "sk-secretvalue"},
            "config": {"adapters": [{"name": "secret-name", "path": "/secret"}], "auth": "sk-secretvalue"}
        },
        "provenance_ms": provenance_ms
    })
}

/// How often the stand-in serving `main` was asked for provenance.
fn asked_times(s: &Arc<Supervisor>) -> u64 {
    instance(s, "main").port.map_or(0, |p| get(p, "/test/provenance-asked").trim().parse().unwrap_or(0))
}

fn listed(s: &Arc<Supervisor>, name: &str) -> Value {
    serde_json::to_value(instance(s, name)).unwrap()
}

fn no_secret(what: &str, v: &Value) {
    for secret in ["secret", "/secret", "sk-secretvalue"] {
        assert!(!v.to_string().contains(secret), "{what} holds {secret}: {v}");
    }
}

/// Both halves, tied to the process and the load; provenance asked once for the load; only named fields kept.
#[test]
fn the_effective_settings_come_from_both_halves_and_name_what_differs() {
    let h = Home::new();
    let model = h.profile("main", shaped(0), json!({"context": {"mode": "fixed", "tokens": 8192}, "kv": "q8", "slots": 2}));
    let s = h.supervisor();
    let i = serving(&s, "main");
    until("provenance is there", Duration::from_secs(10), || listed(&s, "main")["effective"]["provenance"] == "done");
    let v = listed(&s, "main");
    assert_eq!(v["asked"], json!({"source": "profile", "context": 8192, "kv": "q8", "slots": 2, "gpu": null}), "{v}");
    let e = &v["effective"];
    let live = s.telemetry_get(None, None).unwrap();
    assert_eq!(live["telemetry"][0]["loaded_context"], json!(8192));
    assert_eq!(live["telemetry"][0]["loaded_gpu_layers"], json!(22));
    assert_eq!((&e["pid"], &e["started_at"], &e["load_generation"]), (&json!(i.pid), &json!(i.started_at), &json!(1)), "{e}");
    assert_eq!(
        (&e["context"], &e["slots"], &e["kv"], &e["device"], &e["gpu_layers"], &e["threads"]),
        (&json!(8192), &json!(2), &json!("q8"), &json!("Test GPU"), &json!(22), &json!(8)),
        "{e}"
    );
    assert_eq!((&e["template"], &e["sampling"]["top_k"]), (&json!("qwen3"), &json!(20)));
    assert_eq!(e["lora"], json!({"loaded": true, "sha256": DIGEST}), "a digest, never a path or a name");
    let fields: Vec<&str> = v["differences"].as_array().unwrap().iter().filter_map(|d| d["field"].as_str()).collect();
    assert_eq!(fields, ["draft", "batching"], "{v}");
    assert_eq!(v["differences"][0]["reason"], json!("the draft model's vocabulary differs"));
    assert_eq!(v["differences"][1]["severity"], json!("info"));
    assert_eq!(
        v["artifact"],
        json!({"path": model, "size_bytes": std::fs::metadata(&model).unwrap().len(), "sha256": null, "sha256_state": "hashing", "check": "none"})
    );
    no_secret("the instance", &v);
    no_secret("status", &s.status().unwrap());
    // Asked once for the load, however often the keeper looks.
    std::thread::sleep(Duration::from_millis(1500));
    assert_eq!(asked_times(&s), 1);
}

/// A slow provenance holds up nothing: the instance serves, its first half is there, the second is pending.
#[test]
fn a_slow_provenance_does_not_hold_up_the_start() {
    let h = Home::new();
    h.profile("main", shaped(4000), json!({}));
    let s = h.supervisor();
    let started = std::time::Instant::now();
    serving(&s, "main");
    assert!(started.elapsed() < Duration::from_secs(3), "the start waited: {:?}", started.elapsed());
    until("the first half is there", Duration::from_secs(5), || listed(&s, "main")["effective"]["template"] == "qwen3");
    let v = listed(&s, "main");
    assert_eq!((&v["effective"]["provenance"], &v["effective"]["device"]), (&json!("pending"), &Value::Null), "{v}");
    assert_eq!((&v["artifact"]["sha256_state"], &v["artifact"]["check"]), (&json!("unknown"), &json!("unknown")), "not known yet");
    until("it was asked", Duration::from_secs(5), || asked_times(&s) == 1);
}

/// An answer for an earlier load is not kept: the first load's answer comes late, after an unload, a reload and the
/// new load's own answer, and is dropped. It would otherwise stand in place of the new one.
#[test]
fn an_answer_for_an_earlier_load_is_not_kept() {
    let h = Home::new();
    let mut how = shaped(3000);
    how["caps"]["provenance_first_only"] = json!(true);
    how["caps"]["number_answers"] = json!(true);
    h.profile("main", how, json!({}));
    let s = h.supervisor();
    let i = serving(&s, "main");
    until("the first load's provenance is asked", Duration::from_secs(5), || asked_times(&s) == 1);
    let port = i.port.unwrap();
    get(port, "/unload");
    until("nothing loaded, nothing effective", Duration::from_secs(5), || listed(&s, "main")["effective"].is_null());
    // A turn loads it again: a new load, whose own answer comes at once.
    // Only the completed turn matters. Polling for a short busy interval can miss the whole request.
    let reply: Value = serde_json::from_str(&get(port, "/turn?100")).unwrap();
    assert_eq!(reply["finish_reason"], "stop");
    until("the new load's answer", Duration::from_secs(10), || listed(&s, "main")["effective"]["device"] == json!("Test GPU #2"));
    assert_eq!(listed(&s, "main")["effective"]["load_generation"], json!(2));
    // The first answer arrives now, late, for the first load.
    std::thread::sleep(Duration::from_millis(3500));
    let v = listed(&s, "main");
    assert_eq!((&v["effective"]["device"], &v["effective"]["load_generation"]), (&json!("Test GPU #2"), &json!(2)), "{v}");
    assert_eq!(asked_times(&s), 2, "each load asked once");
}

/// A stopped instance keeps no effective settings or artifact; its next start reads its own.
#[test]
fn a_stop_leaves_nothing_effective_and_a_new_start_reads_its_own() {
    let h = Home::new();
    h.profile("main", shaped(0), json!({}));
    let s = h.supervisor();
    let first = serving(&s, "main");
    until("done", Duration::from_secs(10), || listed(&s, "main")["effective"]["provenance"] == "done");
    done(&s, &s.stop(Kind::Stop, "main", true, None).unwrap());
    let v = listed(&s, "main");
    assert!(v["effective"].is_null() && v["artifact"].is_null() && v["differences"].is_null(), "{v}");
    assert_eq!(v["asked"]["source"], json!("profile"), "what it was started with stays");
    let op = done(&s, &s.start("main", None, None, StartedBy::Cli).unwrap());
    assert_eq!(op.phase, Phase::Done);
    until("the new start's", Duration::from_secs(10), || listed(&s, "main")["effective"]["provenance"] == "done");
    let v = listed(&s, "main");
    assert_ne!(v["effective"]["pid"], json!(first.pid));
    assert_eq!(v["effective"]["started_at"], json!(instance(&s, "main").started_at));
}

/// An override instance: asked holds only its shown option values, and Runner's reasons are not kept when the
/// override holds private values.
#[test]
fn an_override_shows_only_what_its_redaction_shows() {
    let h = Home::new();
    let model = h.dir.path().join("own.gguf");
    std::fs::write(&model, shaped(0).to_string()).unwrap();
    h.made(&model);
    let local = h.paths.local_folder().join("local");
    std::fs::create_dir_all(h.paths.local_folder()).unwrap();
    std::fs::write(&local, format!("file={}\nargs=-c 8192 --kv q8 --api-key sk-secretvalue\nenv=A=sk-secretvalue\n", model.display()))
        .unwrap();
    h.made(&local);
    let s = h.supervisor();
    let a = s
        .resolve_role(
            dojo_runner::roles::Resolve { base_revision: None, role: Some(dojo_runner::roles::Role::Primary), harness: None },
            StartedBy::Cli,
        )
        .unwrap();
    assert_eq!(s.operation(a["wait"].as_str().unwrap(), true).unwrap().phase, Phase::Done);
    let name = s.instances().unwrap().into_iter().find(|i| Some(i.instance_id.as_str()) == a["instance_id"].as_str()).unwrap().name;
    until("done", Duration::from_secs(10), || listed(&s, &name)["effective"]["provenance"] == "done");
    let v = listed(&s, &name);
    assert_eq!(v["asked"], json!({"source": "override", "context": 8192, "kv": "q8", "slots": 1, "gpu": null}), "{v}");
    let draft = v["differences"].as_array().unwrap().iter().find(|d| d["field"] == "draft").cloned().unwrap();
    assert!(draft["reason"].as_str().unwrap().starts_with("(not kept"), "{draft}");
    assert!(v["effective"]["draft"]["reason"].as_str().unwrap().starts_with("(not kept"));
    no_secret("the instance", &v);
    assert_eq!(v["artifact"]["path"], json!(model));
}

/// The trust word is Runner's verdict on the model's signature at load, and nothing of the bundle besides.
#[test]
fn the_trust_word_is_runners_verdict_on_the_signature() {
    for (status, check) in [("verified", "signed"), ("unverified", "signature_unverified")] {
        let h = Home::new();
        let mut how = shaped(0);
        how["provenance"]["model"]["signature"] =
            json!({"status": status, "subject_digest": "ab", "curve": "P-256", "hash": "sha256", "resource": "/secret/path/model.gguf"});
        h.profile("main", how, json!({}));
        let s = h.supervisor();
        serving(&s, "main");
        until("done", Duration::from_secs(10), || listed(&s, "main")["effective"]["provenance"] == "done");
        let v = listed(&s, "main");
        assert_eq!(v["artifact"]["check"], json!(check), "{v}");
        no_secret("the instance", &v);
    }
}
