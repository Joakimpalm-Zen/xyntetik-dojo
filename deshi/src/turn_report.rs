//! Deshi's `RunnerTurn` reports: one model request to a local Runner role, as the Pi extension reports it
//! (`tools/dojo-pi.ts`), so Dojo's Runner controller sees Deshi's turns beside Pi's.
//!
//! A report goes out only from a pane Dojo bound to a Runner role (`DOJO_RUNNER_ROLE` primary or helper). Two go
//! out for each request: one when it is sent, and one when it ends or is cut off. Only measurements cross: numbers,
//! short code words and the request, run and session ids. Each field is taken from Runner's own answer only when it
//! is there and has the expected form, so nothing is filled in. Dojo filters the report again before its
//! controller sees it.
use chrono::{DateTime, SecondsFormat, Utc};
use serde_json::{Map, Value, json};
use std::time::{Duration, Instant};

/// Largest report that is sent. A larger one is dropped, as the Pi extension drops it.
pub const MAX_TURN_REPORT_BYTES: usize = 65_536;
/// Most entries of each closure list that are named.
const MAX_CLOSURE_FIELDS: usize = 128;

/// Whether `DOJO_RUNNER_ROLE` binds this pane to a local Runner role.
pub fn is_local_runner_role(role: Option<&str>) -> bool {
    matches!(role.map(|r| r.trim().to_ascii_lowercase()).as_deref(), Some("primary" | "helper"))
}

/// A request that was sent and has not ended.
#[derive(Debug, Clone)]
pub struct OpenTurn {
    pub request_id: String,
    pub run_id: Option<String>,
    pub session_id: Option<String>,
    sent_at: DateTime<Utc>,
    sent: Instant,
}

/// What the end of a request showed.
#[derive(Debug, Clone, Default)]
pub struct TurnEnd<'a> {
    /// Seconds from sending to the first visible output, as Deshi measured it.
    pub first_visible_seconds: Option<f64>,
    pub finish_reason: Option<&'a str>,
    /// Runner's `usage` and `runner_telemetry` objects, as it sent them.
    pub usage: Option<&'a Value>,
    pub telemetry: Option<&'a Value>,
    /// The request was cancelled, failed or cut off.
    pub cut_off: bool,
}

fn credential_like(v: &str, token: Option<&str>) -> bool {
    let lower = v.to_ascii_lowercase();
    ["sk-", "pk-", "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_", "hf_", "xoxa-", "xoxb-", "xoxp-", "bearer"]
        .iter()
        .any(|p| lower.starts_with(p))
        || token.is_some_and(|t| !t.is_empty() && v == t)
}

fn non_neg_int(v: Option<&Value>) -> Option<Value> {
    let v = v?;
    v.as_u64().map(Value::from).or_else(|| {
        v.as_f64().filter(|f| f.is_finite() && *f >= 0.0 && *f <= 9_007_199_254_740_991.0).map(|f| Value::from(f.floor() as u64))
    })
}

fn non_neg_float(v: Option<&Value>) -> Option<Value> {
    v?.as_f64().filter(|f| f.is_finite() && *f >= 0.0).map(Value::from)
}

/// `^[a-z][a-z0-9_]{0,31}$`
fn short_word(v: Option<&Value>, token: Option<&str>) -> Option<Value> {
    let s = v?.as_str()?;
    let b = s.as_bytes();
    let ok = !b.is_empty() && b.len() <= 32 && b[0].is_ascii_lowercase()
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || *c == b'_');
    (ok && !credential_like(s, token)).then(|| json!(s))
}

/// `^[a-z][a-z0-9_.-]{0,31}$`
fn source_word(v: Option<&Value>, token: Option<&str>) -> Option<Value> {
    let s = v?.as_str()?;
    let b = s.as_bytes();
    let ok = !b.is_empty() && b.len() <= 32 && b[0].is_ascii_lowercase()
        && b.iter().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || matches!(c, b'_' | b'.' | b'-'));
    (ok && !credential_like(s, token)).then(|| json!(s))
}

/// `^[A-Za-z0-9._:-]{1,max}$`, and no credential.
fn safe_identifier(s: &str, max: usize, token: Option<&str>) -> bool {
    (1..=max).contains(&s.len())
        && s.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b':' | b'-'))
        && !credential_like(s, token)
}

/// A JSON pointer or a plain field path: `^(?:/[A-Za-z0-9._~/-]{0,127}|[A-Za-z_][A-Za-z0-9_.]{0,63})$`.
fn closure_pointer(v: &Value) -> Option<String> {
    let s = v.as_str()?;
    let b = s.as_bytes();
    let pointer = b.first() == Some(&b'/')
        && b.len() <= 128
        && b[1..].iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'~' | b'/' | b'-'));
    let field = !b.is_empty() && b.len() <= 64 && (b[0].is_ascii_alphabetic() || b[0] == b'_')
        && b[1..].iter().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'_' | b'.'));
    (pointer || field).then(|| s.to_string())
}

fn put(out: &mut Map<String, Value>, key: &str, v: Option<Value>) {
    if let Some(v) = v {
        out.insert(key.into(), v);
    }
}

fn put_bool(out: &mut Map<String, Value>, key: &str, v: Option<&Value>) {
    if let Some(b) = v.and_then(Value::as_bool) {
        out.insert(key.into(), json!(b));
    }
}

/// Runner's `runner_telemetry` with only the fields the Pi extension passes on, each in its expected form
/// (`sanitizeRunnerTelemetry` in `tools/dojo-pi.ts`).
pub fn sanitize_telemetry(raw: &Value, token: Option<&str>) -> Option<Value> {
    let raw = raw.as_object()?;
    let mut out = Map::new();
    for key in ["prompt_cached_tokens", "prompt_forked_tokens", "prompt_eval_tokens", "generation_tokens", "major_page_faults"] {
        put(&mut out, key, non_neg_int(raw.get(key)));
    }
    for key in ["generation_seconds", "generation_tok_s"] {
        put(&mut out, key, non_neg_float(raw.get(key)));
    }
    for key in ["page_fault_counter", "finish_detail", "prompt_reuse"] {
        put(&mut out, key, short_word(raw.get(key), token));
    }
    put_bool(&mut out, "speculative", raw.get("speculative"));
    if let Some(ctx) = raw.get("context").and_then(Value::as_object) {
        let id = ctx.get("id").and_then(Value::as_str).filter(|id| safe_identifier(id, 64, token));
        if let (Some(id), Some(tokens)) = (id, non_neg_int(ctx.get("tokens"))) {
            out.insert("context".into(), json!({ "id": id, "tokens": tokens }));
        }
    }
    let section = |name: &str, ints: &[&str], floats: &[&str], bools: &[&str]| -> Option<Value> {
        let src = raw.get(name)?.as_object()?;
        let mut m = Map::new();
        for key in floats {
            put(&mut m, key, non_neg_float(src.get(*key)));
        }
        for key in ints {
            put(&mut m, key, non_neg_int(src.get(*key)));
        }
        for key in bools {
            put_bool(&mut m, key, src.get(*key));
        }
        (!m.is_empty()).then_some(Value::Object(m))
    };
    let timing = section(
        "timing",
        &["prefill_tokens"],
        &["queue_seconds", "tokenize_seconds", "device_wait_seconds", "prefill_seconds", "prefill_tok_s", "first_visible_seconds"],
        &[],
    );
    put(&mut out, "timing", timing);
    put(&mut out, "reasoning_budget", section("reasoning_budget", &["max_tokens", "tokens"], &[], &["forced_close"]));
    let guard = section("loop_guard", &["span", "repeats", "window", "max_closes", "interventions"], &[], &["ended_turn"]);
    put(&mut out, "loop_guard", guard);
    let decision =
        section("decision", &["decisions", "at_token"], &["confirm_below", "min_chosen_prob", "min_margin"], &["needs_confirmation"]);
    put(&mut out, "decision", decision);
    if let Some(closure) = raw.get("closure").and_then(Value::as_object) {
        match closure.get("fields") {
            None | Some(Value::Null) => {
                out.insert("closure".into(), json!({ "fields": null }));
            }
            Some(Value::Object(fields)) => {
                let list = |name: &str| -> Vec<String> {
                    let items = fields.get(name).and_then(Value::as_array).map(Vec::as_slice).unwrap_or_default();
                    items.iter().filter_map(closure_pointer).take(MAX_CLOSURE_FIELDS).collect()
                };
                out.insert("closure".into(), json!({ "fields": { "synthesized": list("synthesized"), "completed": list("completed") } }));
            }
            Some(_) => {}
        }
    }
    if let Some(spec) = raw.get("speculation").and_then(Value::as_object) {
        let mut m = Map::new();
        put(&mut m, "source", source_word(spec.get("source"), token));
        for key in ["rounds", "drafted", "accepted"] {
            put(&mut m, key, non_neg_int(spec.get(key)));
        }
        if !m.is_empty() {
            out.insert("speculation".into(), Value::Object(m));
        }
    }
    Some(Value::Object(out))
}

fn stamp(t: DateTime<Utc>) -> String {
    t.to_rfc3339_opts(SecondsFormat::Millis, true)
}

impl OpenTurn {
    /// None when the request id is not a short plain token: a report could not name it.
    pub fn new(request_id: &str, run_id: Option<String>, session_id: &str) -> Option<Self> {
        safe_identifier(request_id, 64, None).then(|| Self {
            request_id: request_id.into(),
            run_id,
            session_id: safe_identifier(session_id, 128, None).then(|| session_id.into()),
            sent_at: Utc::now(),
            sent: Instant::now(),
        })
    }

    /// The report sent with the request.
    pub fn started(&self) -> Value {
        json!({ "turn": {
            "request_id": self.request_id, "run_id": self.run_id, "session_id": self.session_id, "sent_at": stamp(self.sent_at),
        }})
    }

    /// The report at its end, from what Runner answered. `token` is the pane's own, which no field may carry.
    pub fn ended(&self, end: &TurnEnd, token: Option<&str>) -> Value {
        let ended_at = self.sent_at + chrono::Duration::from_std(self.sent.elapsed()).unwrap_or_default();
        let visible = end.first_visible_seconds.filter(|s| !end.cut_off && s.is_finite() && *s >= 0.0).map(|s| {
            let at = self.sent_at + chrono::Duration::from_std(Duration::from_secs_f64(s)).unwrap_or_default();
            stamp(at.min(ended_at))
        });
        let usage = end.usage.and_then(Value::as_object);
        let counted = |key: &str| usage.and_then(|u| non_neg_int(u.get(key))).and_then(|v| v.as_u64());
        let (prompt, completion, output, total) =
            (counted("prompt_tokens"), counted("completion_tokens"), counted("output_tokens"), counted("total_tokens"));
        let reasoning = usage.and_then(|u| {
            ["completion_tokens_details", "output_tokens_details"]
                .iter()
                .find_map(|d| non_neg_int(u.get(*d).and_then(|d| d.get("reasoning_tokens"))))
        });
        let mut usage_out = Map::new();
        if !end.cut_off {
            put(&mut usage_out, "completion_tokens", completion.map(Value::from));
            put(&mut usage_out, "output_tokens", output.map(Value::from));
            if let Some(r) = reasoning {
                usage_out.insert("output_tokens_details".into(), json!({ "reasoning_tokens": r }));
            }
        }
        let telemetry = end.telemetry.and_then(|t| sanitize_telemetry(t, token));
        let engine = |key: &str| telemetry.as_ref().and_then(|t| t.get(key)).and_then(Value::as_u64);
        // As the Pi extension counts it: Runner's total, else prompt and answer, else what Runner says it read.
        let generated = completion.or(output);
        let context = total
            .filter(|t| *t > 0)
            .or_else(|| prompt.zip(generated).map(|(p, g)| p.saturating_add(g)).filter(|t| *t > 0))
            .or_else(|| {
                let (cached, eval) = (engine("prompt_cached_tokens")?, engine("prompt_eval_tokens")?);
                let tokens = generated.or(engine("generation_tokens")).unwrap_or(0);
                Some(cached.saturating_add(eval).saturating_add(tokens)).filter(|t| *t > 0)
            });
        let finish = if end.cut_off { None } else { short_word(end.finish_reason.map(Value::from).as_ref(), token) };
        json!({ "turn": {
            "request_id": self.request_id,
            "run_id": self.run_id,
            "session_id": self.session_id,
            "sent_at": stamp(self.sent_at),
            "first_visible_at": visible,
            "ended_at": stamp(ended_at),
            "finish_reason": finish,
            "context_tokens": context,
            "usage": (!usage_out.is_empty()).then_some(Value::Object(usage_out)),
            "harness": end.cut_off.then(|| json!({ "cut_off": true })),
            "runner_telemetry": telemetry,
        }})
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_local_role_reports() {
        for (role, reports) in [(Some("primary"), true), (Some(" Helper "), true), (Some(""), false), (Some("box"), false), (None, false)] {
            assert_eq!(is_local_runner_role(role), reports, "{role:?}");
        }
    }

    #[test]
    fn telemetry_keeps_only_known_fields_in_their_form() {
        let raw = json!({
            "prompt_cached_tokens": 400, "prompt_eval_tokens": 112.9, "generation_tokens": -3, "generation_seconds": 0.8,
            "generation_tok_s": "fast", "prompt_reuse": "extended", "finish_detail": "Has Upper", "page_fault_counter": "hf_secret",
            "speculative": true, "fault": "free text", "repeated_tool_calls": [1],
            "context": { "id": "dojo-abc", "tokens": 900 },
            "timing": { "prefill_seconds": 0.2, "prefill_tokens": 112, "first_visible_seconds": "x", "other": 1 },
            "loop_guard": { "interventions": 1, "ended_turn": false, "text": "no" },
            "closure": { "fields": { "synthesized": ["/args/path", "bad path!", 7], "completed": ["content"] } },
            "speculation": { "source": "draft-model", "rounds": 3, "accepted": 2 },
        });
        let out = sanitize_telemetry(&raw, Some("tok")).unwrap();
        assert_eq!(out, json!({
            "prompt_cached_tokens": 400, "prompt_eval_tokens": 112, "generation_seconds": 0.8, "prompt_reuse": "extended",
            "speculative": true, "context": { "id": "dojo-abc", "tokens": 900 },
            "timing": { "prefill_seconds": 0.2, "prefill_tokens": 112 },
            "loop_guard": { "interventions": 1, "ended_turn": false },
            "closure": { "fields": { "synthesized": ["/args/path"], "completed": ["content"] } },
            "speculation": { "source": "draft-model", "rounds": 3, "accepted": 2 },
        }));
        let leaked = sanitize_telemetry(&json!({ "context": { "id": "tok", "tokens": 1 }, "prompt_reuse": "tok" }), Some("tok")).unwrap();
        assert_eq!(leaked, json!({}), "the pane's token is never named");
        assert_eq!(sanitize_telemetry(&json!("text"), None), None);
    }

    #[test]
    fn a_report_names_only_what_runner_said() {
        let open = OpenTurn::new("dojo-0123456789ab", Some("run-1".into()), "11111111-1111-4111-8111-111111111111").unwrap();
        let started = open.started();
        assert_eq!(started["turn"]["request_id"], json!("dojo-0123456789ab"));
        assert!(started["turn"]["sent_at"].as_str().unwrap().ends_with('Z'));
        let usage = json!({ "prompt_tokens": 512, "completion_tokens": 48, "total_tokens": 560,
                            "completion_tokens_details": { "reasoning_tokens": 20 } });
        let telemetry = json!({ "prompt_cached_tokens": 400, "prompt_eval_tokens": 112 });
        let end = TurnEnd { first_visible_seconds: Some(0.3), finish_reason: Some("tool_calls"), usage: Some(&usage),
                            telemetry: Some(&telemetry), cut_off: false };
        let t = open.ended(&end, None)["turn"].clone();
        assert_eq!((&t["context_tokens"], &t["finish_reason"]), (&json!(560), &json!("tool_calls")));
        assert_eq!(t["usage"], json!({ "completion_tokens": 48, "output_tokens_details": { "reasoning_tokens": 20 } }));
        assert!(t["harness"].is_null() && t["first_visible_at"].is_string());
        assert!(t["first_visible_at"].as_str() <= t["ended_at"].as_str());
        // Without Runner's counts nothing is made up: no usage, no context.
        let bare = open.ended(&TurnEnd::default(), None)["turn"].clone();
        assert!(bare["usage"].is_null() && bare["context_tokens"].is_null() && bare["runner_telemetry"].is_null());
        assert!(bare["finish_reason"].is_null() && bare["first_visible_at"].is_null());
        // Runner's own counts stand in for usage it did not send.
        let engine = json!({ "prompt_cached_tokens": 10, "prompt_eval_tokens": 5, "generation_tokens": 2 });
        let t = open.ended(&TurnEnd { telemetry: Some(&engine), ..TurnEnd::default() }, None)["turn"].clone();
        assert_eq!(t["context_tokens"], json!(17));
        // A cut-off request keeps its measurements of the engine and says that it was cut off.
        let t = open.ended(&TurnEnd { cut_off: true, first_visible_seconds: Some(0.1), finish_reason: Some("stop"),
                                      usage: Some(&usage), ..TurnEnd::default() }, None)["turn"].clone();
        assert_eq!(t["harness"], json!({ "cut_off": true }));
        assert!(t["first_visible_at"].is_null() && t["finish_reason"].is_null() && t["usage"].is_null());
    }

    #[test]
    fn context_totals_saturate_for_large_runner_counts() {
        let open = OpenTurn::new("dojo-large", None, "test").unwrap();
        let usage = json!({"prompt_tokens": u64::MAX, "completion_tokens": 1});
        let cached = json!({"prompt_cached_tokens": u64::MAX, "prompt_eval_tokens": 1});
        let generated = json!({"prompt_cached_tokens": 1, "prompt_eval_tokens": 1, "generation_tokens": u64::MAX});
        for end in [
            TurnEnd { usage: Some(&usage), ..TurnEnd::default() },
            TurnEnd { telemetry: Some(&cached), ..TurnEnd::default() },
            TurnEnd { telemetry: Some(&generated), ..TurnEnd::default() },
        ] {
            assert_eq!(open.ended(&end, None)["turn"]["context_tokens"], json!(u64::MAX));
        }
    }

    #[test]
    fn an_id_that_is_no_plain_token_is_not_reported() {
        assert!(OpenTurn::new("has space", None, "s").is_none());
        assert!(OpenTurn::new(&"x".repeat(65), None, "s").is_none());
        let open = OpenTurn::new("dojo-1", None, "not a session").unwrap();
        assert!(open.started()["turn"]["session_id"].is_null());
    }
}
