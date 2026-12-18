//! What a server says about itself over HTTP: Runner's `/health`, `/v1/capabilities` and `/v1/models`.
use crate::http::{self, HttpError};
use serde::{Deserialize, Serialize};
use serde_json::Value;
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
    })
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
    }
}
