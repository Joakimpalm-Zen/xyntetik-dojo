//! What a server says about itself over HTTP: Runner's `/health`, `/v1/capabilities` and `/v1/models`.
use crate::http::{self, HttpError};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::net::SocketAddr;
use std::time::Duration;

/// What `/health` says about the model. Runner leaves the field out when it has several slots, since those
/// hold the model for as long as the process runs. Read as "null" it would show every such server as
/// unloaded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Resident {
    Loaded(String),
    Unloaded,
    NotSaid,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct LiveSlot {
    pub slot: u64,
    pub phase: String,
    pub prompt_tokens: u64,
    pub prompt_done: u64,
    pub generated: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Health {
    pub ok: bool,
    pub resident: Resident,
    pub active_requests: Option<u64>,
    pub load_generation: Option<u64>,
    /// A request waits for its model to be loaded.
    pub loading: bool,
    pub rss_bytes: Option<u64>,
    pub phys_footprint_bytes: Option<u64>,
    pub requests: Vec<LiveSlot>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Capabilities {
    pub pid: Option<u32>,
    pub version: Option<String>,
    /// The model that is loaded, from the list of models: `resident` beside it is null with several slots.
    pub resident: Option<String>,
    pub slots: Option<u64>,
    /// None while nothing is loaded. Runner says 0 then.
    pub context: Option<u64>,
    /// `tool_protocol.family` from `/v1/capabilities` (`"none"` when unsupported, `None` when absent or unloaded).
    pub tool_protocol: Option<String>,
    /// What the load runs with, as `running` reads it: named fields of known kinds, and nothing else.
    pub running: Value,
}

#[derive(Debug)]
pub enum ProbeError {
    /// Nothing listens there, or it did not answer in time.
    Silent(String),
    /// Something answered, and it is not what was asked for.
    NotIt(String),
}

fn get(addr: SocketAddr, path: &str, timeout: Duration) -> Result<Value, ProbeError> {
    let r = http::request(addr, "GET", path, timeout).map_err(|e| match e {
        HttpError::Malformed(m) => ProbeError::NotIt(m),
        e => ProbeError::Silent(e.to_string()),
    })?;
    if !(200..300).contains(&r.status) {
        return Err(ProbeError::NotIt(format!("{path} answered {}", r.status)));
    }
    serde_json::from_slice(&r.body).map_err(|_| ProbeError::NotIt(format!("{path} did not answer with JSON")))
}

fn text(v: &Value, key: &str) -> Option<String> {
    v.get(key).and_then(Value::as_str).map(str::to_string)
}

fn read_health(v: &Value) -> Health {
    let requests: Vec<LiveSlot> = v
        .get("requests")
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .enumerate()
                .filter_map(|(idx, r)| {
                    let phase = text(r, "phase")?;
                    Some(LiveSlot {
                        slot: r.get("slot").and_then(Value::as_u64).unwrap_or(idx as u64),
                        phase,
                        prompt_tokens: r.get("prompt_tokens").and_then(Value::as_u64).unwrap_or(0),
                        prompt_done: r.get("prompt_done").and_then(Value::as_u64).unwrap_or(0),
                        generated: r.get("generated").and_then(Value::as_u64).unwrap_or(0),
                    })
                })
                .collect()
        })
        .unwrap_or_default();
    Health {
        ok: v.get("status").and_then(Value::as_str) == Some("ok"),
        resident: match v.get("resident") {
            Some(Value::String(s)) => Resident::Loaded(s.clone()),
            Some(Value::Null) => Resident::Unloaded,
            _ => Resident::NotSaid,
        },
        active_requests: v.get("active_requests").and_then(Value::as_u64),
        load_generation: v.get("load_generation").and_then(Value::as_u64),
        loading: requests.iter().any(|r| r.phase == "loading"),
        rss_bytes: v.get("rss_bytes").and_then(Value::as_u64),
        phys_footprint_bytes: v.get("phys_footprint_bytes").and_then(Value::as_u64),
        requests,
    }
}

fn read_capabilities(v: &Value) -> Option<Capabilities> {
    if v.get("object").and_then(Value::as_str) != Some("runner.capabilities") {
        return None;
    }
    let listed = v
        .get("models")
        .and_then(Value::as_array)
        .and_then(|a| a.iter().find(|m| m.get("resident").and_then(Value::as_bool) == Some(true)).and_then(|m| text(m, "id")));
    Some(Capabilities {
        pid: v.get("pid").and_then(Value::as_u64).and_then(|p| u32::try_from(p).ok()),
        version: text(v, "version"),
        resident: text(v, "resident").or(listed),
        slots: v.get("slots").and_then(Value::as_u64),
        context: v.get("context").and_then(Value::as_u64).filter(|c| *c > 0),
        tool_protocol: v.get("tool_protocol").and_then(|tp| text(tp, "family")),
        running: running(v),
    })
}

/// Free text that Runner wrote, as it may be kept: no control character, at most `max` characters.
fn bounded(v: &Value, max: usize) -> Option<String> {
    v.as_str().map(|s| s.chars().filter(|c| !c.is_control()).take(max).collect())
}

/// What `/v1/capabilities` says the load runs with, by name and kind only: whatever else Runner
/// writes there is not kept. It costs Runner no read of the model file.
fn running(v: &Value) -> Value {
    let (d, b, s) = (&v["draft"], &v["batching"], &v["sampling"]);
    let draft = d.is_object().then(|| {
        json!({
            "requested": d["requested"].as_bool(),
            "active": d["active"].as_bool(),
            "source": d["source"].as_str().filter(|s| matches!(*s, "model" | "mtp" | "lookup")),
            "reason": bounded(&d["reason"], 256),
        })
    });
    let batching = b.is_object().then(|| json!({"engaged": b["engaged"].as_bool(), "reason": bounded(&b["reason"], 256)}));
    let sampling = s.is_object().then(|| {
        json!({
            "preset": bounded(&s["preset"], 64),
            "temperature": s["temperature"].as_f64(),
            "top_p": s["top_p"].as_f64(),
            "top_k": s["top_k"].as_i64(),
            "min_p": s["min_p"].as_f64(),
            "repeat_penalty": s["repeat_penalty"].as_f64(),
        })
    });
    json!({
        "context": v["context"].as_u64().filter(|c| *c > 0),
        "slots": v["slots"].as_u64(),
        "draft": draft,
        "batching": batching,
        "sampling": sampling,
        "template": bounded(&v["template"], 64),
        "tool_protocol": v.get("tool_protocol").and_then(|tp| bounded(&tp["family"], 64)),
    })
}

/// What `/v1/runner/provenance` says, as far as it is read here.
#[derive(Debug, Clone, PartialEq)]
pub struct Provenance {
    /// A model is resident, and these are its facts.
    pub loaded: bool,
    /// The load they are of.
    pub generation: Option<u64>,
    pub facts: Value,
}

/// Ask a Runner what it runs with on the device side, and what it knows of its model file. The
/// first time this is asked of a load, Runner begins to hash the whole model file on a thread of its own (it reads
/// the file once, and a reload of the same file keeps the digest): this program reads no model file itself, and
/// asks this once for each load. Only named fields of known kinds are kept: no path, no adapter name, no
/// configuration as Runner writes it.
pub fn provenance(addr: SocketAddr, timeout: Duration) -> Result<Provenance, ProbeError> {
    read_provenance(&get(addr, "/v1/runner/provenance", timeout)?)
        .ok_or_else(|| ProbeError::NotIt("/v1/runner/provenance is not a Runner's".into()))
}

fn read_provenance(v: &Value) -> Option<Provenance> {
    if v.get("object").and_then(Value::as_str) != Some("runner.provenance") {
        return None;
    }
    let (p, m, a) = (&v["profile"], &v["model"], &v["adapter"]);
    let digest = |x: &Value| x.as_str().filter(|d| d.len() == 64 && d.bytes().all(|b| b.is_ascii_hexdigit())).map(str::to_ascii_lowercase);
    let state = m["sha256_state"].as_str().filter(|s| matches!(*s, "hashing" | "done" | "changed_since_load" | "unreadable"));
    let lora = a.is_object().then(|| json!({"loaded": true, "sha256": digest(&a["sha256"])}));
    let facts = json!({
        "device": bounded(&p["device"], 128),
        "gpu": p["gpu"].as_bool(),
        "gpu_layers": p["gpu_layers"].as_u64(),
        "threads": p["threads"].as_u64(),
        "kv": bounded(&p["kv"], 16),
        "context": p["ctx"].as_u64(),
        "slots": p["slots"].as_u64(),
        "lora": lora,
        "sha256": if state == Some("done") { digest(&m["sha256"]) } else { None },
        "sha256_state": state.unwrap_or("unknown"),
        "size_bytes": m["size"].as_u64(),
        // Runner's verdict on the model's signature bundle at load, by its word only. A failed one refuses the load.
        "signature": m["signature"]["status"].as_str().filter(|s| matches!(*s, "verified" | "unverified")),
    });
    Some(Provenance { loaded: m.is_object() && p.is_object(), generation: m["load_generation"].as_u64(), facts })
}

pub fn health(addr: SocketAddr, timeout: Duration) -> Result<Health, ProbeError> {
    get(addr, "/health", timeout).map(|v| read_health(&v))
}

pub fn capabilities(addr: SocketAddr, timeout: Duration) -> Result<Capabilities, ProbeError> {
    read_capabilities(&get(addr, "/v1/capabilities", timeout)?)
        .ok_or_else(|| ProbeError::NotIt("/v1/capabilities is not a Runner's".into()))
}

/// What a server nobody here started is (3.3): a Runner by its capabilities, else whatever lists models.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Identity {
    pub server: Option<String>,
    pub pid: Option<u32>,
    pub version: Option<String>,
    pub model: Option<String>,
    pub context: Option<u64>,
    pub slots: Option<u64>,
    pub tool_protocol: Option<String>,
}

/// None when nothing answers there.
pub fn identify(addr: SocketAddr, timeout: Duration) -> Option<Identity> {
    match capabilities(addr, timeout) {
        Ok(c) => {
            return Some(Identity {
                server: Some("runner".into()),
                pid: c.pid,
                version: c.version,
                model: c.resident,
                context: c.context,
                slots: c.slots,
                tool_protocol: c.tool_protocol,
            });
        }
        Err(ProbeError::Silent(_)) => return None,
        Err(ProbeError::NotIt(_)) => {}
    }
    let first = match get(addr, "/v1/models", timeout) {
        Ok(v) => v.get("data").and_then(Value::as_array).and_then(|a| a.first().cloned()),
        // It went away between the two questions.
        Err(ProbeError::Silent(_)) => return None,
        Err(ProbeError::NotIt(_)) => None,
    };
    Some(match first {
        Some(m) => Identity { server: text(&m, "owned_by"), model: text(&m, "id"), ..Identity::default() },
        None => Identity::default(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    // The answers below are Runner 1.25.1's own, cut to the fields that matter here.
    #[test]
    fn a_server_with_several_slots_is_not_unloaded() {
        let h = read_health(&json!({"status":"ok","version":"1.25.1","active_requests":0,"load_generation":1}));
        assert_eq!(h.resident, Resident::NotSaid);
        let c = read_capabilities(&json!({"object":"runner.capabilities","version":"1.25.1","pid":7,"resident":null,
            "slots":2,"context":4096,"tool_protocol":{"family":"qwen3_xml","native":true},"models":[{"id":"m.gguf","resident":true}]}))
        .unwrap();
        assert_eq!((c.resident.as_deref(), c.slots, c.tool_protocol.as_deref()), (Some("m.gguf"), Some(2), Some("qwen3_xml")));
        let c_none = read_capabilities(&json!({"object":"runner.capabilities","pid":7,"slots":1,"context":4096,
            "tool_protocol":{"family":"none","native":false},"models":[{"id":"olmo3.gguf","resident":true}]}))
        .unwrap();
        assert_eq!(c_none.tool_protocol.as_deref(), Some("none"));
    }

    #[test]
    fn an_unloaded_server_has_no_context_rather_than_zero() {
        let h = read_health(&json!({"status":"ok","resident":null,"active_requests":0}));
        assert_eq!((h.resident, h.loading), (Resident::Unloaded, false));
        let h = read_health(&json!({"status":"ok","resident":null,"active_requests":1,"requests":[{"phase":"loading"}]}));
        assert_eq!((h.resident, h.loading), (Resident::Unloaded, true));
        let c = read_capabilities(&json!({"object":"runner.capabilities","pid":7,"resident":null,"slots":1,
            "context":0,"models":[{"id":"m.gguf","resident":false}]}))
        .unwrap();
        assert_eq!((c.resident, c.context), (None, None));
        let busy = read_health(&json!({
            "status":"ok","active_requests":2,"load_generation":1,
            "requests":[
                {"slot":0,"phase":"prefill","prompt_tokens":41200,"prompt_done":8200,"generated":0},
                {"slot":1,"phase":"generate","prompt_tokens":1024,"prompt_done":1024,"generated":312}
            ]
        }));
        assert_eq!(busy.requests.len(), 2);
        assert_eq!((busy.requests[0].slot, busy.requests[0].phase.as_str(), busy.requests[0].prompt_done), (0, "prefill", 8200));
        assert_eq!((busy.requests[1].slot, busy.requests[1].phase.as_str(), busy.requests[1].generated), (1, "generate", 312));
    }

    /// A server that gives these answers, one to a connection, and is gone.
    fn serve(answers: Vec<String>) -> SocketAddr {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        std::thread::spawn(move || {
            for a in answers {
                let (mut s, _) = l.accept().unwrap();
                let (mut seen, mut b) = (Vec::new(), [0; 1024]);
                while !seen.ends_with(b"\r\n\r\n") {
                    let n = s.read(&mut b).unwrap();
                    seen.extend_from_slice(&b[..n]);
                }
                s.write_all(a.as_bytes()).unwrap();
            }
        });
        addr
    }

    #[test]
    fn a_server_that_goes_away_while_it_is_asked_is_not_there() {
        let t = Duration::from_secs(5);
        let none = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n";
        assert_eq!(identify(serve(vec![String::new()]), t), None, "before its answer");
        assert_eq!(identify(serve(vec!["HTTP/1.1 20".into()]), t), None, "inside its answer");
        assert_eq!(identify(serve(vec![none.into(), String::new()]), t), None, "between two answers");
        assert_eq!(identify(serve(vec![none.into(), none.into()]), t), Some(Identity::default()), "one that stays");
        let long = "x".repeat(70_000);
        assert_eq!(identify(serve(vec![long.clone(), long]), t), Some(Identity::default()), "one that speaks no HTTP");
    }

    #[test]
    fn something_else_is_not_a_runner() {
        assert!(read_capabilities(&json!({"object":"list"})).is_none());
        assert!(read_provenance(&json!({"object":"list"})).is_none());
    }

    /// Runner 1.26.0's `/v1/capabilities`, byte for byte as its `sb_fmt` writes it: sampling defaults with two
    /// decimals, a draft that was not asked for (no `source`, no `reason`), batching that is on (no `reason`).
    const CAPS_1_26_0: &str = r#"{"object":"runner.capabilities","version":"1.26.0","pid":4242,"swap":false,"resident":null,"slots":1,"draft":{"requested":false,"active":false},"batching":{"engaged":true},"context":4096,"models":[{"id":"m.gguf","resident":true}],"agent_profile":null,"mtp":{"declared_layers":0,"consumed":false},"decision_head":null,"sampling":{"preset":null,"temperature":0.80,"top_p":0.95,"top_k":40,"min_p":0.05,"repeat_penalty":1.00},"template":"chatml","tool_protocol":{"family":"none","native":false}}"#;

    /// Its `/v1/runner/provenance` for a load whose digest is not taken yet, with an adapter.
    const PROVENANCE_1_26_0: &str = r#"{"object":"runner.provenance","build":{"binary_sha256":"00","compiler":"gcc","commit":null,"dirty":null,"os":"linux","arch":"x86_64"},"model":{"id":"m.gguf","path":"/models/m.gguf","sha256":null,"sha256_state":"hashing","size":8589934592,"loaded_utc":"2026-12-18T16:00:00Z","load_generation":3,"signature":null,"envelope":{"state":"unclassified","detail":""}},"adapter":{"path":"/models/a.gguf","sha256":"ABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABABAB","scale":1,"signature":null},"profile":{"device":"cpu","gpu":false,"gpu_layers":0,"threads":8,"ctx":4096,"kv":"f16","batch":64,"slots":1},"config":{"sampling":{"preset":null,"temperature":0.8,"top_k":40,"top_p":0.95,"min_p":0.05,"repeat_penalty":1},"template":"chatml","template_forced":false,"draft":null,"max_tokens_cap":0,"reasoning_budget":0,"loop_guard":false,"ignore_eos":false,"request_timeout_s":0,"adapters":[],"signature_policy":{"required":false,"trusted_key":false},"force_uncertified":false},"statement":"x"}"#;

    #[test]
    fn runner_1_26_0_answers_are_read_with_their_exact_kinds() {
        let caps = read_capabilities(&serde_json::from_str(CAPS_1_26_0).unwrap()).unwrap();
        assert_eq!(
            caps.running,
            json!({
                "context": 4096, "slots": 1,
                "draft": {"requested": false, "active": false, "source": null, "reason": null},
                "batching": {"engaged": true, "reason": null},
                "sampling": {"preset": null, "temperature": 0.8, "top_p": 0.95, "top_k": 40, "min_p": 0.05, "repeat_penalty": 1.0},
                "template": "chatml", "tool_protocol": "none",
            })
        );
        let prov = read_provenance(&serde_json::from_str(PROVENANCE_1_26_0).unwrap()).unwrap();
        assert_eq!((prov.loaded, prov.generation), (true, Some(3)));
        assert_eq!(
            prov.facts,
            json!({
                "device": "cpu", "gpu": false, "gpu_layers": 0, "threads": 8, "kv": "f16", "context": 4096, "slots": 1,
                "lora": {"loaded": true, "sha256": "abababababababababababababababababababababababababababababababab"},
                "sha256": null, "sha256_state": "hashing", "size_bytes": 8589934592_u64, "signature": null,
            })
        );
        // No path, no configuration, no build, no statement and nothing of a signature bundle is kept.
        let kept = prov.facts.to_string();
        for never in ["/models", "binary_sha256", "statement", "subject_digest", "signature_policy"] {
            assert!(!kept.contains(never), "{never} in {kept}");
        }
    }

    #[test]
    fn what_is_absent_negative_or_unknown_is_left_unknown() {
        // While nothing is loaded: context 0, no model, no profile.
        let unloaded = json!({"object": "runner.capabilities", "pid": 1, "slots": 1, "context": 0, "draft": {"requested": true, "active": false,
            "reason": "no draft model\u{7}loaded"}, "batching": {"engaged": false, "reason": "one slot"}, "sampling": {"preset": "p", "temperature": -1,
            "top_k": -1, "top_p": "high"}, "template": 7});
        let r = read_capabilities(&unloaded).unwrap().running;
        assert_eq!((&r["context"], &r["template"], &r["tool_protocol"]), (&Value::Null, &Value::Null, &Value::Null));
        assert_eq!(r["draft"]["reason"], json!("no draft modelloaded"), "a control character is not kept");
        assert_eq!(
            (&r["sampling"]["temperature"], &r["sampling"]["top_k"], &r["sampling"]["top_p"], &r["sampling"]["min_p"]),
            (&json!(-1.0), &json!(-1), &Value::Null, &Value::Null)
        );
        let none = read_provenance(&json!({"object": "runner.provenance", "model": null, "adapter": null, "profile": null})).unwrap();
        assert!(!none.loaded && none.generation.is_none());
        assert_eq!(
            (&none.facts["sha256_state"], &none.facts["lora"], &none.facts["device"]),
            (&json!("unknown"), &Value::Null, &Value::Null)
        );
        // A negative count is no count; an unknown state is unknown; a digest with a wrong length is no digest.
        let odd = json!({"object": "runner.provenance", "model": {"sha256": "abc", "sha256_state": "verified", "size": -5, "load_generation": 2},
            "profile": {"device": "x".repeat(500), "gpu": "yes", "gpu_layers": -1, "threads": 2.5, "kv": "q8"}});
        let f = read_provenance(&odd).unwrap().facts;
        assert_eq!(
            (&f["gpu_layers"], &f["threads"], &f["gpu"], &f["size_bytes"]),
            (&Value::Null, &Value::Null, &Value::Null, &Value::Null)
        );
        assert_eq!((&f["sha256"], &f["sha256_state"], f["device"].as_str().unwrap().len()), (&Value::Null, &json!("unknown"), 128));
        // A signature's verdict by its word, and nothing else of the bundle.
        let signed = |status: &str| {
            let v = json!({"object": "runner.provenance", "profile": {}, "model": {"signature": {"status": status, "subject_digest": "ab",
                "curve": "P-256", "hash": "sha256", "resource": "/models/m.gguf"}}});
            read_provenance(&v).unwrap().facts["signature"].clone()
        };
        assert_eq!((signed("verified"), signed("unverified"), signed("failed")), (json!("verified"), json!("unverified"), Value::Null));
        // A digest Runner says is done is kept, in lowercase.
        let done = json!({"object": "runner.provenance", "model": {"sha256": "AB".repeat(32), "sha256_state": "done"}, "profile": {}});
        assert_eq!(read_provenance(&done).unwrap().facts["sha256"], json!("ab".repeat(32)));
    }
}
