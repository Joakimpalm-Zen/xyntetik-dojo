//! Pane activity, turn measurements and reliability events.
use super::*;

// ------------------------------------------------ turns, panes, and events

const PREFILL_RATE_MIN_TOKENS: u64 = 64;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PinnedContextView {
    pub id: String,
    pub tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnPromptView {
    pub total_tokens: Measurement<u64>,
    pub cached_tokens: Measurement<u64>,
    pub evaluated_tokens: Measurement<u64>,
    pub reused_share: Measurement<f64>,
    pub reason: Option<String>,
    pub reason_message: Option<String>,
    pub pinned: Option<PinnedContextView>,
    pub known_cause: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextMarkerView {
    pub code: String,
    pub tokens: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnContextView {
    pub window_tokens: Measurement<u64>,
    pub used_tokens: Measurement<u64>,
    pub markers: Vec<ContextMarkerView>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnDecodeView {
    pub tokens: Measurement<u64>,
    pub seconds: Measurement<f64>,
    pub tok_s: Measurement<f64>,
    pub ms_per_token: Measurement<f64>,
    pub derived: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnPrefillView {
    pub tokens: Measurement<u64>,
    pub seconds: Measurement<f64>,
    pub tok_s: Measurement<f64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnSpeculationView {
    pub source: String,
    pub rounds: u64,
    pub drafted: u64,
    pub accepted: u64,
    pub acceptance: Measurement<f64>,
    pub tokens_per_step: Measurement<f64>,
    pub derived: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnWaitsView {
    pub queue_s: Measurement<f64>,
    pub tokenize_s: Measurement<f64>,
    pub device_s: Measurement<f64>,
    pub first_visible_runner_s: Measurement<f64>,
    pub first_visible_user_s: Measurement<f64>,
    pub connection_s: Measurement<f64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnPageFaultsView {
    pub count: Measurement<u64>,
    pub kind: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct TurnReliabilityView {
    pub reasoning_tokens: Measurement<u64>,
    pub answer_tokens: Measurement<u64>,
    pub events: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnView {
    pub instance_id: Option<String>,
    pub endpoint_id: Option<String>,
    pub request_id: String,
    pub run_id: Option<String>,
    pub session_id: Option<String>,
    pub pane_name: Option<String>,
    pub role: Option<Role>,
    pub ended_at: String,
    pub load_generation: Option<u64>,
    pub finish_reason: Option<String>,
    pub finish_detail: Option<String>,
    pub prompt: TurnPromptView,
    pub context: TurnContextView,
    pub decode: TurnDecodeView,
    pub prefill: TurnPrefillView,
    pub speculation: Option<TurnSpeculationView>,
    pub waits: TurnWaitsView,
    pub page_faults: TurnPageFaultsView,
    pub reliability: TurnReliabilityView,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TurnListResponse {
    pub turns: Vec<TurnView>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventSeverity {
    Info,
    Warning,
    Error,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReliabilityEventView {
    pub event_id: String,
    pub instance_id: Option<String>,
    pub endpoint_id: Option<String>,
    pub at: String,
    pub code: String,
    pub message: String,
    pub severity: EventSeverity,
    pub request_id: Option<String>,
    pub pane_name: Option<String>,
    pub role: Option<Role>,
    pub details: serde_json::Map<String, Value>,
    pub held_by_harness: Option<bool>,
}

impl ReliabilityEventView {
    pub(crate) fn mark_held(&mut self, request: &str) {
        if self.code == "low_confidence" && self.request_id.as_deref() == Some(request) {
            self.held_by_harness = Some(true);
            self.message = self.message.replace("Nothing was held back", "Held by the harness");
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct EventListResponse {
    pub events: Vec<ReliabilityEventView>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PaneUseParams {
    pub pane_id: String,
    pub pane_name: String,
    pub harness: crate::roles::Harness,
    pub role: Role,
    pub instance_id: Option<String>,
    pub endpoint_id: Option<String>,
    #[serde(default)]
    pub busy: bool,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PaneReleaseParams {
    pub pane_id: String,
}

/// Known numeric and status fields from `harness` in `turn.report`. Unknown fields are ignored and
/// no prompt or answer text is ever retained.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct HarnessTurnInput {
    pub low_watermark_tokens: Option<u64>,
    pub high_watermark_tokens: Option<u64>,
    pub soft_budget_tokens: Option<u64>,
    #[serde(rename = "reserved_output_tokens")]
    pub _reserved_output_tokens: Option<u64>,
    pub compaction_point_tokens: Option<u64>,
    pub compacted: Option<bool>,
    pub cut_off: Option<bool>,
    pub held_by_harness: Option<bool>,
    pub output_tokens: Option<u64>,
    pub reasoning_tokens: Option<u64>,
    pub first_visible_seconds: Option<f64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct OutputTokensDetailsInput {
    pub reasoning_tokens: Option<u64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct TurnUsageInput {
    pub completion_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub output_tokens_details: Option<OutputTokensDetailsInput>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerTimingInput {
    pub queue_seconds: Option<f64>,
    pub tokenize_seconds: Option<f64>,
    pub device_wait_seconds: Option<f64>,
    pub prefill_seconds: Option<f64>,
    pub prefill_tokens: Option<u64>,
    pub prefill_tok_s: Option<f64>,
    pub first_visible_seconds: Option<f64>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerPinnedContextInput {
    pub id: String,
    pub tokens: u64,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerReasoningBudgetInput {
    pub max_tokens: Option<u64>,
    pub tokens: Option<u64>,
    #[serde(default)]
    pub forced_close: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerLoopGuardInput {
    pub span: Option<u64>,
    pub repeats: Option<u64>,
    pub window: Option<u64>,
    pub max_closes: Option<u64>,
    pub interventions: Option<u64>,
    #[serde(default)]
    pub ended_turn: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerDecisionInput {
    pub confirm_below: Option<f64>,
    pub decisions: Option<u64>,
    pub min_chosen_prob: Option<f64>,
    pub min_margin: Option<f64>,
    pub at_token: Option<u64>,
    #[serde(default)]
    pub needs_confirmation: bool,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerClosureFieldsInput {
    #[serde(default)]
    pub synthesized: Vec<String>,
    #[serde(default)]
    pub completed: Vec<String>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerClosureInput {
    pub fields: Option<RunnerClosureFieldsInput>,
}

#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerSpeculationInput {
    pub source: Option<String>,
    pub rounds: Option<u64>,
    pub drafted: Option<u64>,
    pub accepted: Option<u64>,
}

/// Known numeric and reason fields from Runner's `runner_telemetry` object. Unknown fields are ignored.
#[derive(Debug, Clone, Default, Deserialize)]
pub struct RunnerTelemetryInput {
    pub prompt_cached_tokens: Option<u64>,
    #[serde(rename = "prompt_forked_tokens")]
    pub _prompt_forked_tokens: Option<u64>,
    pub prompt_eval_tokens: Option<u64>,
    pub generation_tokens: Option<u64>,
    pub generation_seconds: Option<f64>,
    pub generation_tok_s: Option<f64>,
    pub major_page_faults: Option<u64>,
    pub page_fault_counter: Option<String>,
    pub finish_detail: Option<String>,
    pub prompt_reuse: Option<String>,
    pub context: Option<RunnerPinnedContextInput>,
    pub timing: Option<RunnerTimingInput>,
    pub reasoning_budget: Option<RunnerReasoningBudgetInput>,
    pub loop_guard: Option<RunnerLoopGuardInput>,
    pub decision: Option<RunnerDecisionInput>,
    pub closure: Option<RunnerClosureInput>,
    #[serde(default)]
    pub speculative: bool,
    pub speculation: Option<RunnerSpeculationInput>,
}

/// Outer `turn.report` parameters (`d82.5.6.md` sections 3.3, 4, and 6).
/// Unknown outer parameters are rejected while inner `harness`, `usage`, and `runner_telemetry` drop unknown fields.
#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TurnReportParams {
    pub pane_id: String,
    pub request_id: String,
    #[serde(default)]
    pub run_id: Option<String>,
    #[serde(default)]
    pub session_id: Option<String>,
    #[serde(default)]
    pub sent_at: Option<String>,
    #[serde(default)]
    pub first_visible_at: Option<String>,
    #[serde(default)]
    pub ended_at: Option<String>,
    #[serde(default)]
    pub finish_reason: Option<String>,
    #[serde(default)]
    pub context_tokens: Option<u64>,
    #[serde(default)]
    pub usage: Option<TurnUsageInput>,
    #[serde(default)]
    pub harness: Option<HarnessTurnInput>,
    #[serde(default)]
    pub runner_telemetry: Option<RunnerTelemetryInput>,
}

impl TurnReportParams {
    /// True when this is the first (start) report rather than the finished-turn report.
    pub fn is_start_only(&self) -> bool {
        self.ended_at.is_none()
            && self.finish_reason.is_none()
            && self.runner_telemetry.is_none()
            && self.harness.as_ref().is_none_or(|h| h.held_by_harness.is_none() && h.cut_off != Some(true))
    }
}

/// Runner accepts 1 to 64 characters from `A-Z a-z 0-9 . _ : -` (`d82.5.6.md` section 3.3).
pub fn valid_request_id(id: &str) -> bool {
    (1..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric() || b"._:-".contains(&b))
}

/// All `prompt_reuse` words documented in Runner's MANUAL (`d82.5.8.md` section 3.1).
pub const KNOWN_PROMPT_REUSE_WORDS: &[&str] = &[
    "extended",
    "kv",
    "turn_anchor",
    "turn_mark",
    "snapshot",
    "preamble_snapshot",
    "prefix_cache",
    "scored_rows",
    "recurrent_reset",
    "ring_reset",
    "rope_set",
    "mismatch",
    "none",
];

pub fn prompt_reuse_sentence(word: &str) -> String {
    match word {
        "extended" => "Continued where the last turn ended".into(),
        "kv" => "Reused up to the first difference".into(),
        "turn_anchor" | "turn_mark" => "Resumed at the last turn's start".into(),
        "snapshot" | "preamble_snapshot" => "Loaded from a saved snapshot".into(),
        "prefix_cache" => "Reused a start shared with another conversation".into(),
        "scored_rows" => "Kept the part below a scoring request".into(),
        "recurrent_reset" => "This model could not go back to the change, so it read everything".into(),
        "ring_reset" => "The sliding cache no longer held the start, so it read everything".into(),
        "rope_set" => "The prompt's length changed the model's position set, so it read everything".into(),
        "mismatch" => "The prompt differs from its first token".into(),
        "none" => "New slot, or reuse was off".into(),
        other => other.to_string(),
    }
}

/// Parse an RFC 3339 timestamp (`YYYY-MM-DDTHH:MM:SS[.fraction](Z|[+-]HH:MM)`) into Unix milliseconds.
pub fn parse_rfc3339_ms(s: &str) -> Option<i128> {
    let s = s.trim();
    if s.len() < 20 {
        return None;
    }
    let year: i64 = s.get(0..4)?.parse().ok()?;
    if s.as_bytes().get(4) != Some(&b'-') || s.as_bytes().get(7) != Some(&b'-') {
        return None;
    }
    let month: i64 = s.get(5..7)?.parse().ok()?;
    let day: i64 = s.get(8..10)?.parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    if !matches!(s.as_bytes().get(10), Some(b'T' | b't' | b' ')) {
        return None;
    }
    let hour: i64 = s.get(11..13)?.parse().ok()?;
    let minute: i64 = s.get(14..16)?.parse().ok()?;
    let second: i64 = s.get(17..19)?.parse().ok()?;
    if s.as_bytes().get(13) != Some(&b':') || s.as_bytes().get(16) != Some(&b':') {
        return None;
    }
    if hour > 23 || minute > 59 || second > 60 {
        return None;
    }
    let mut rest = s.get(19..)?;
    let mut millis: i64 = 0;
    if let Some(after_dot) = rest.strip_prefix('.') {
        let digits_len = after_dot.bytes().take_while(u8::is_ascii_digit).count();
        if digits_len == 0 {
            return None;
        }
        let frac = &after_dot[..digits_len];
        let mut padded = [b'0'; 3];
        for (i, b) in frac.bytes().take(3).enumerate() {
            padded[i] = b;
        }
        millis = std::str::from_utf8(&padded).ok()?.parse().ok()?;
        rest = &after_dot[digits_len..];
    }
    let offset_minutes: i64 = if matches!(rest, "Z" | "z") {
        0
    } else if rest.len() == 6 && matches!(rest.as_bytes()[0], b'+' | b'-') && rest.as_bytes()[3] == b':' {
        let sign = if rest.as_bytes()[0] == b'-' { -1 } else { 1 };
        let oh: i64 = rest[1..3].parse().ok()?;
        let om: i64 = rest[4..6].parse().ok()?;
        sign * (oh * 60 + om)
    } else {
        return None;
    };

    // Civil date to days since 1970-01-01 (Howard Hinnant's algorithm, inverse of `contract::rfc3339`).
    let y = year - i64::from(month <= 2);
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let m_adj = if month > 2 { month - 3 } else { month + 9 };
    let doy = (153 * m_adj + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;

    let utc_secs = days * 86_400 + hour * 3_600 + minute * 60 + second - offset_minutes * 60;
    Some(i128::from(utc_secs) * 1_000 + i128::from(millis))
}

#[derive(Debug, Clone)]
pub struct OpenRequestRecord {
    pub request_id: String,
    pub pane_id: String,
    pub pane_name: String,
    pub role: Role,
    pub run_id: Option<String>,
    pub session_id: Option<String>,
    pub sent_at: String,
    pub start_load_generation: Option<u64>,
}

pub struct BuildTurnContext<'a> {
    pub instance_id: Option<String>,
    pub endpoint_id: Option<String>,
    pub is_runner_target: bool,
    pub pane_name: String,
    pub role: Role,
    pub slots_total: Option<u64>,
    pub context_window: Option<u64>,
    pub context_window_at: Option<String>,
    pub current_load_generation: Option<u64>,
    pub open_request: Option<&'a OpenRequestRecord>,
    /// Prior finished turns on this target in oldest-to-newest order.
    pub prior_turns: &'a [TurnView],
}

fn determine_known_cause(
    session_key: &str,
    compacted: bool,
    reloaded_during_turn: bool,
    current_load: Option<u64>,
    slots_total: Option<u64>,
    prior_turns: &[TurnView],
) -> Option<String> {
    if compacted {
        return Some("compaction".into());
    }
    if reloaded_during_turn {
        return Some("reload".into());
    }
    fn key_of(t: &TurnView) -> &str {
        t.session_id.as_deref().or(t.pane_name.as_deref()).unwrap_or("")
    }
    let mut saw_same_session_same_load = false;
    let mut saw_same_session_other_load = false;
    let mut last_same_idx = None;
    for (idx, t) in prior_turns.iter().enumerate() {
        if key_of(t) == session_key && !session_key.is_empty() {
            if t.load_generation == current_load {
                saw_same_session_same_load = true;
                last_same_idx = Some(idx);
            } else {
                saw_same_session_other_load = true;
            }
        }
    }
    if !saw_same_session_same_load {
        if saw_same_session_other_load {
            return Some("reload".into());
        }
        return Some("first_turn".into());
    }
    if let (Some(slots), Some(last_idx)) = (slots_total.filter(|s| *s > 0), last_same_idx) {
        let mut distinct_in_load = std::collections::BTreeSet::new();
        distinct_in_load.insert(session_key);
        for t in prior_turns.iter().filter(|t| t.load_generation == current_load) {
            let k = key_of(t);
            if !k.is_empty() {
                distinct_in_load.insert(k);
            }
        }
        let mut distinct_between = std::collections::BTreeSet::new();
        for t in &prior_turns[last_idx + 1..] {
            if t.load_generation == current_load {
                let k = key_of(t);
                if !k.is_empty() && k != session_key {
                    distinct_between.insert(k);
                }
            }
        }
        if (distinct_in_load.len() as u64) > slots && (distinct_between.len() as u64) >= slots {
            return Some("slot_shared".into());
        }
    }
    None
}

/// Build a `TurnView`, `TurnDecodeSummary`, and reliability events from a completed `turn.report`.
pub fn build_turn_and_events(
    ctx: &BuildTurnContext<'_>,
    report: &TurnReportParams,
    mut next_event_id: impl FnMut() -> String,
) -> (TurnView, TurnDecodeSummary, Vec<ReliabilityEventView>) {
    let ended_at = report.ended_at.clone().unwrap_or_else(crate::contract::now);
    let sent_at = report.sent_at.clone().or_else(|| ctx.open_request.map(|o| o.sent_at.clone()));
    let run_id = report.run_id.clone().or_else(|| ctx.open_request.and_then(|o| o.run_id.clone()));
    let session_id = report.session_id.clone().or_else(|| ctx.open_request.and_then(|o| o.session_id.clone()));
    let harness = report.harness.as_ref();
    let rt = report.runner_telemetry.as_ref();

    let finish_detail = rt.and_then(|r| r.finish_detail.clone());
    let cut_off = finish_detail.as_deref() == Some("shutdown")
        || harness.and_then(|h| h.cut_off) == Some(true)
        || (ctx.is_runner_target && rt.is_none());
    let missing_rt_reason = if cut_off {
        "The turn was cut off"
    } else if !ctx.is_runner_target {
        "Attached server is not a Runner"
    } else {
        "Runner telemetry was not reported"
    };

    let reloaded_during_turn = match (ctx.open_request.and_then(|o| o.start_load_generation), ctx.current_load_generation) {
        (Some(start_g), Some(now_g)) => start_g != now_g,
        _ => false,
    };
    let session_key = session_id.as_deref().unwrap_or(&ctx.pane_name);
    let known_cause = determine_known_cause(
        session_key,
        harness.and_then(|h| h.compacted) == Some(true),
        reloaded_during_turn,
        ctx.current_load_generation,
        ctx.slots_total,
        ctx.prior_turns,
    );

    // 1. Prompt reuse.
    let (prompt, prompt_total_opt) = if let Some(r) = rt
        && let (Some(cached), Some(eval)) = (r.prompt_cached_tokens, r.prompt_eval_tokens)
    {
        let total = cached.saturating_add(eval);
        let share = if total > 0 {
            Measurement::measured(cached as f64 / total as f64, "ratio", &ended_at, "turn")
        } else {
            Measurement::unavailable("ratio", "turn", "Prompt had 0 tokens")
        };
        let reason = r.prompt_reuse.clone();
        let reason_message = reason.as_deref().map(prompt_reuse_sentence);
        let pinned = r.context.as_ref().map(|c| PinnedContextView { id: c.id.clone(), tokens: c.tokens });
        (
            TurnPromptView {
                total_tokens: Measurement::measured(total, "tokens", &ended_at, "turn"),
                cached_tokens: Measurement::measured(cached, "tokens", &ended_at, "turn"),
                evaluated_tokens: Measurement::measured(eval, "tokens", &ended_at, "turn"),
                reused_share: share,
                reason,
                reason_message,
                pinned,
                known_cause,
            },
            Some(total),
        )
    } else {
        (
            TurnPromptView {
                total_tokens: Measurement::unavailable("tokens", "turn", missing_rt_reason),
                cached_tokens: Measurement::unavailable("tokens", "turn", missing_rt_reason),
                evaluated_tokens: Measurement::unavailable("tokens", "turn", missing_rt_reason),
                reused_share: Measurement::unavailable("ratio", "turn", missing_rt_reason),
                reason: None,
                reason_message: None,
                pinned: None,
                known_cause,
            },
            None,
        )
    };

    // 2. Decode figures.
    let explicit_gen_tokens = report
        .usage
        .as_ref()
        .and_then(|u| u.completion_tokens.or(u.output_tokens))
        .or_else(|| harness.and_then(|h| h.output_tokens))
        .or_else(|| rt.and_then(|r| r.generation_tokens));

    let (decode, gen_tokens_opt, gen_seconds_opt) = if let Some(r) = rt {
        let gen_s = r.generation_seconds;
        let tok_s_val = r.generation_tok_s;
        let mut derived = Vec::new();
        let derived_tokens = match (explicit_gen_tokens, gen_s, tok_s_val) {
            (Some(t), _, _) => Some(t),
            (None, Some(s), Some(rate)) if s >= 0.0 && rate >= 0.0 && (s * rate).is_finite() => {
                derived.push("tokens".into());
                Some((s * rate).round() as u64)
            }
            _ => None,
        };
        let tokens_m = match derived_tokens {
            Some(t) => Measurement::measured(t, "tokens", &ended_at, "turn"),
            None => Measurement::unavailable("tokens", "turn", "Generated token count was not reported"),
        };
        let seconds_m = match gen_s {
            Some(s) if s.is_finite() && s >= 0.0 => Measurement::measured(s, "seconds", &ended_at, "turn"),
            _ => Measurement::unavailable("seconds", "turn", missing_rt_reason),
        };
        let active_decode = derived_tokens.unwrap_or(1) > 0;
        let (tok_s_m, ms_m) = match tok_s_val {
            Some(rate) if active_decode && rate.is_finite() && rate > 0.0 => {
                derived.push("ms_per_token".into());
                (Measurement::measured(rate, "tok_s", &ended_at, "turn"), Measurement::measured(1000.0 / rate, "ms", &ended_at, "turn"))
            }
            _ => {
                let why = if !active_decode { "No tokens were generated" } else { missing_rt_reason };
                (Measurement::unavailable("tok_s", "turn", why), Measurement::unavailable("ms", "turn", why))
            }
        };
        (TurnDecodeView { tokens: tokens_m, seconds: seconds_m, tok_s: tok_s_m, ms_per_token: ms_m, derived }, derived_tokens, gen_s)
    } else {
        let tokens_m = match explicit_gen_tokens {
            Some(t) => Measurement::measured(t, "tokens", &ended_at, "harness"),
            None => Measurement::unavailable("tokens", "turn", missing_rt_reason),
        };
        (
            TurnDecodeView {
                tokens: tokens_m,
                seconds: Measurement::unavailable("seconds", "turn", missing_rt_reason),
                tok_s: Measurement::unavailable("tok_s", "turn", missing_rt_reason),
                ms_per_token: Measurement::unavailable("ms", "turn", missing_rt_reason),
                derived: Vec::new(),
            },
            explicit_gen_tokens,
            None,
        )
    };

    // 3. Context window and markers.
    let window_tokens = match ctx.context_window {
        Some(w) => {
            Measurement::measured(w, "tokens", ctx.context_window_at.clone().unwrap_or_else(|| ended_at.clone()), "runner_capabilities")
        }
        None => Measurement::unavailable("tokens", "runner_capabilities", "Effective context window is not known"),
    };
    let used_tokens = match (prompt_total_opt, gen_tokens_opt) {
        (Some(p), Some(g)) => Measurement::measured(p.saturating_add(g), "tokens", &ended_at, "turn"),
        _ => match report.context_tokens {
            Some(ct) => Measurement::measured(ct, "tokens", &ended_at, "harness"),
            None => Measurement::unavailable("tokens", "turn", missing_rt_reason),
        },
    };
    let mut markers = Vec::new();
    if let Some(h) = harness {
        if let Some(t) = h.low_watermark_tokens {
            markers.push(ContextMarkerView { code: "low_watermark".into(), tokens: t });
        }
        if let Some(t) = h.high_watermark_tokens {
            markers.push(ContextMarkerView { code: "high_watermark".into(), tokens: t });
        }
        if let Some(t) = h.soft_budget_tokens {
            markers.push(ContextMarkerView { code: "soft_budget".into(), tokens: t });
        }
        if let Some(t) = h.compaction_point_tokens {
            markers.push(ContextMarkerView { code: "compaction_point".into(), tokens: t });
        }
    }
    let context = TurnContextView { window_tokens, used_tokens, markers };

    // 4. Prefill figures (rate hidden below 64 tokens per `d82.5.8.md` section 3.3).
    let timing = rt.and_then(|r| r.timing.as_ref());
    let (prefill, prefill_s_opt) = if let Some(tm) = timing {
        let p_tok = tm.prefill_tokens;
        let p_sec = tm.prefill_seconds;
        let tokens_m = p_tok.map_or_else(
            || Measurement::unavailable("tokens", "turn", missing_rt_reason),
            |v| Measurement::measured(v, "tokens", &ended_at, "turn"),
        );
        let seconds_m = p_sec.filter(|v| v.is_finite() && *v >= 0.0).map_or_else(
            || Measurement::unavailable("seconds", "turn", missing_rt_reason),
            |v| Measurement::measured(v, "seconds", &ended_at, "turn"),
        );
        let tok_s_m = match (p_tok, tm.prefill_tok_s) {
            (Some(n), _) if n < PREFILL_RATE_MIN_TOKENS => {
                Measurement::unavailable("tok_s", "turn", "Fewer than 64 prompt tokens were read")
            }
            (Some(_), Some(rate)) if rate.is_finite() && rate > 0.0 => Measurement::measured(rate, "tok_s", &ended_at, "turn"),
            _ => Measurement::unavailable("tok_s", "turn", missing_rt_reason),
        };
        (TurnPrefillView { tokens: tokens_m, seconds: seconds_m, tok_s: tok_s_m }, p_sec)
    } else {
        (
            TurnPrefillView {
                tokens: Measurement::unavailable("tokens", "turn", missing_rt_reason),
                seconds: Measurement::unavailable("seconds", "turn", missing_rt_reason),
                tok_s: Measurement::unavailable("tok_s", "turn", missing_rt_reason),
            },
            None,
        )
    };

    // 5. Speculation (`None` unless speculative walk ran).
    let speculation = rt.and_then(|r| {
        let sp = r.speculation.as_ref().filter(|_| r.speculative || r.speculation.is_some())?;
        let source = sp.source.clone().unwrap_or_else(|| "grammar".into());
        let rounds = sp.rounds.unwrap_or(0);
        let drafted = sp.drafted.unwrap_or(0);
        let accepted = sp.accepted.unwrap_or(0);
        let mut derived = Vec::new();
        let acceptance = if drafted > 0 {
            derived.push("acceptance".into());
            Measurement::measured(accepted as f64 / drafted as f64, "ratio", &ended_at, "turn")
        } else {
            Measurement::unavailable("ratio", "turn", "No draft tokens were proposed")
        };
        let tokens_per_step = if rounds > 0 {
            derived.push("tokens_per_step".into());
            Measurement::measured((accepted + rounds) as f64 / rounds as f64, "tokens_per_step", &ended_at, "turn")
        } else {
            Measurement::unavailable("tokens_per_step", "turn", "No verify steps ran")
        };
        Some(TurnSpeculationView { source, rounds, drafted, accepted, acceptance, tokens_per_step, derived })
    });

    // 6. Waits (`d82.5.8.md` section 3.4).
    let sent_ms = sent_at.as_deref().and_then(parse_rfc3339_ms);
    let first_vis_ms = report.first_visible_at.as_deref().and_then(parse_rfc3339_ms);
    let ended_ms = parse_rfc3339_ms(&ended_at);

    let first_visible_user_s = if let Some(s) = harness.and_then(|h| h.first_visible_seconds).filter(|v| v.is_finite() && *v >= 0.0) {
        Measurement::measured(s, "seconds", &ended_at, "harness")
    } else if let (Some(t0), Some(t1)) = (sent_ms, first_vis_ms) {
        Measurement::measured(((t1 - t0).max(0) as f64) / 1000.0, "seconds", &ended_at, "harness")
    } else {
        let why = if report.first_visible_at.is_none() {
            "First visible output time was not reported by the harness"
        } else {
            "Start time was not reported"
        };
        Measurement::unavailable("seconds", "harness", why)
    };

    let (queue_m, tok_m, dev_m, fv_runner_m, runner_sum_opt) = if let Some(tm) = timing {
        let q = tm.queue_seconds.filter(|v| v.is_finite() && *v >= 0.0);
        let tk = tm.tokenize_seconds.filter(|v| v.is_finite() && *v >= 0.0);
        let dv = tm.device_wait_seconds.filter(|v| v.is_finite() && *v >= 0.0);
        let fvr = match tm.first_visible_seconds {
            Some(v) if v.is_finite() && v >= 0.0 => Measurement::measured(v, "seconds", &ended_at, "turn"),
            _ => Measurement::unavailable("seconds", "turn", "Turn produced no visible answer outside reasoning"),
        };
        let sum = match (q, tk, dv, prefill_s_opt, gen_seconds_opt) {
            (Some(a), Some(b), Some(c), Some(d), Some(e)) => Some(a + b + c + d + e),
            _ => None,
        };
        (
            q.map_or_else(
                || Measurement::unavailable("seconds", "turn", missing_rt_reason),
                |v| Measurement::measured(v, "seconds", &ended_at, "turn"),
            ),
            tk.map_or_else(
                || Measurement::unavailable("seconds", "turn", missing_rt_reason),
                |v| Measurement::measured(v, "seconds", &ended_at, "turn"),
            ),
            dv.map_or_else(
                || Measurement::unavailable("seconds", "turn", missing_rt_reason),
                |v| Measurement::measured(v, "seconds", &ended_at, "turn"),
            ),
            fvr,
            sum,
        )
    } else {
        (
            Measurement::unavailable("seconds", "turn", missing_rt_reason),
            Measurement::unavailable("seconds", "turn", missing_rt_reason),
            Measurement::unavailable("seconds", "turn", missing_rt_reason),
            Measurement::unavailable("seconds", "turn", missing_rt_reason),
            None,
        )
    };

    let connection_s = match (sent_ms, ended_ms, runner_sum_opt) {
        (Some(t0), Some(t_end), Some(r_sum)) => {
            let wall_s = ((t_end - t0).max(0) as f64) / 1000.0;
            Measurement::measured((wall_s - r_sum).max(0.0), "seconds", &ended_at, "harness")
        }
        _ => Measurement::unavailable("seconds", "harness", missing_rt_reason),
    };

    let waits = TurnWaitsView {
        queue_s: queue_m,
        tokenize_s: tok_m,
        device_s: dev_m,
        first_visible_runner_s: fv_runner_m,
        first_visible_user_s,
        connection_s,
    };

    // 7. Page faults.
    let (page_faults, had_major_faults) = if let Some(r) = rt
        && let Some(cnt) = r.major_page_faults
    {
        let kind = r.page_fault_counter.clone();
        let major = kind.as_deref() == Some("major") && cnt > 0;
        (TurnPageFaultsView { count: Measurement::measured(cnt, "pages", &ended_at, "turn"), kind }, major)
    } else {
        (TurnPageFaultsView { count: Measurement::unavailable("pages", "turn", missing_rt_reason), kind: None }, false)
    };

    // 8. Reasoning vs answer tokens (`d82.5.9.md` section 3.2) and reliability events (`d82.5.9.md` section 3.3).
    let reasoning_count = rt
        .and_then(|r| r.reasoning_budget.as_ref().and_then(|b| b.tokens))
        .or_else(|| report.usage.as_ref().and_then(|u| u.output_tokens_details.as_ref()?.reasoning_tokens))
        .or_else(|| harness.and_then(|h| h.reasoning_tokens));

    let (reasoning_tokens, answer_tokens) = match (reasoning_count, gen_tokens_opt) {
        (Some(r_tok), Some(tot_gen)) => (
            Measurement::measured(r_tok, "tokens", &ended_at, "turn"),
            Measurement::measured(tot_gen.saturating_sub(r_tok), "tokens", &ended_at, "turn"),
        ),
        _ => {
            let why = if rt.is_none() { missing_rt_reason } else { "Reasoning token count is not reported on this API surface" };
            (Measurement::unavailable("tokens", "turn", why), Measurement::unavailable("tokens", "turn", why))
        }
    };

    let mut events = Vec::new();
    let held = harness.and_then(|h| h.held_by_harness).filter(|b| *b);
    let mut push_event =
        |code: &str, severity: EventSeverity, message: String, details: serde_json::Map<String, Value>, held_flag: Option<bool>| {
            let id = next_event_id();
            events.push(ReliabilityEventView {
                event_id: id,
                instance_id: ctx.instance_id.clone(),
                endpoint_id: ctx.endpoint_id.clone(),
                at: ended_at.clone(),
                code: code.into(),
                message,
                severity,
                request_id: Some(report.request_id.clone()),
                pane_name: Some(ctx.pane_name.clone()),
                role: Some(ctx.role),
                details,
                held_by_harness: held_flag,
            });
        };

    if let Some(r) = rt {
        if let Some(lg) = &r.loop_guard {
            let mut det = serde_json::Map::new();
            if let Some(v) = lg.interventions {
                det.insert("interventions".into(), Value::from(v));
            }
            if let Some(v) = lg.span {
                det.insert("span".into(), Value::from(v));
            }
            if let Some(v) = lg.repeats {
                det.insert("repeats".into(), Value::from(v));
            }
            if let Some(v) = lg.window {
                det.insert("window".into(), Value::from(v));
            }
            if let Some(v) = lg.max_closes {
                det.insert("max_closes".into(), Value::from(v));
            }
            if lg.ended_turn {
                push_event("loop_ended_turn", EventSeverity::Warning, "Runner ended the turn because it kept repeating".into(), det, None);
            } else if lg.interventions.unwrap_or(0) > 0 {
                push_event("loop_closed", EventSeverity::Info, "Runner stopped a repeating passage".into(), det, None);
            }
        }
        if let Some(rb) = &r.reasoning_budget
            && rb.forced_close
        {
            let max_t = rb.max_tokens.or(rb.tokens).unwrap_or(0);
            let mut det = serde_json::Map::new();
            if let Some(v) = rb.max_tokens {
                det.insert("max_tokens".into(), Value::from(v));
            }
            if let Some(v) = rb.tokens {
                det.insert("tokens".into(), Value::from(v));
            }
            push_event(
                "budget_closed",
                EventSeverity::Info,
                format!("Reasoning reached its limit of {} tokens and was closed", comma_u64(max_t)),
                det,
                None,
            );
        }
        if let Some(cl) = &r.closure {
            let mut det = serde_json::Map::new();
            let msg = match &cl.fields {
                None => {
                    det.insert("fields".into(), Value::Null);
                    "Runner completed a cut answer. Which fields is not known".into()
                }
                Some(f) => {
                    let cap = crate::limits::CLOSURE_FIELDS_SHOWN_MAX;
                    let total_fields = f.synthesized.len() + f.completed.len();
                    let take_syn = f.synthesized.len().min(cap);
                    let take_comp = f.completed.len().min(cap - take_syn);
                    let syn_shown: Vec<String> = f.synthesized[..take_syn].to_vec();
                    let comp_shown: Vec<String> = f.completed[..take_comp].to_vec();
                    let omitted = total_fields.saturating_sub(take_syn + take_comp);

                    let mut fields_obj = serde_json::Map::new();
                    fields_obj.insert("synthesized".into(), serde_json::json!(syn_shown));
                    fields_obj.insert("completed".into(), serde_json::json!(comp_shown));
                    det.insert("fields".into(), Value::Object(fields_obj));
                    if omitted > 0 {
                        det.insert("omitted_fields".into(), Value::from(omitted as u64));
                    }

                    let mut text = String::from("Runner completed a cut answer.");
                    if !syn_shown.is_empty() {
                        text += &format!(" Written by Runner, not by the model: {}.", syn_shown.join(", "));
                    }
                    if !comp_shown.is_empty() {
                        text += &format!(" Begun by the model, finished by Runner: {}.", comp_shown.join(", "));
                    }
                    if omitted > 0 {
                        text += &format!(" ({omitted} more not shown)");
                    }
                    text
                }
            };
            push_event("document_closed", EventSeverity::Info, msg, det, None);
        }
        if let Some(dec) = &r.decision
            && dec.needs_confirmation
        {
            let mut det = serde_json::Map::new();
            if let Some(v) = dec.confirm_below {
                det.insert("confirm_below".into(), serde_json::json!(v));
            }
            if let Some(v) = dec.decisions {
                det.insert("decisions".into(), Value::from(v));
            }
            if let Some(v) = dec.min_chosen_prob {
                det.insert("min_chosen_prob".into(), serde_json::json!(v));
            }
            if let Some(v) = dec.min_margin {
                det.insert("min_margin".into(), serde_json::json!(v));
            }
            if let Some(v) = dec.at_token {
                det.insert("at_token".into(), Value::from(v));
            }
            let thresh = dec.confirm_below.unwrap_or(0.0);
            let outcome = if held == Some(true) { "Held by the harness" } else { "Nothing was held back" };
            let msg = match dec.min_chosen_prob {
                Some(p) => format!("The model was unsure: {p:.2}, below your {thresh:.2}. {outcome}"),
                None => format!("The model was unsure, below your {thresh:.2}. {outcome}"),
            };
            push_event("low_confidence", EventSeverity::Info, msg, det, held);
        }
    }
    if cut_off {
        let mut det = serde_json::Map::new();
        if let Some(fd) = &finish_detail {
            det.insert("finish_detail".into(), Value::from(fd.clone()));
        }
        push_event("cut_off", EventSeverity::Warning, "The turn was cut off".into(), det, None);
    }

    let event_ids: Vec<String> = events.iter().map(|e| e.event_id.clone()).collect();
    let reliability = TurnReliabilityView { reasoning_tokens, answer_tokens, events: event_ids };

    let summary = TurnDecodeSummary {
        load_generation: ctx.current_load_generation,
        decode_tokens: gen_tokens_opt.unwrap_or(0),
        decode_tok_s: decode.tok_s.value,
        major_page_faults: had_major_faults,
    };

    let turn = TurnView {
        instance_id: ctx.instance_id.clone(),
        endpoint_id: ctx.endpoint_id.clone(),
        request_id: report.request_id.clone(),
        run_id,
        session_id,
        pane_name: Some(ctx.pane_name.clone()),
        role: Some(ctx.role),
        ended_at,
        load_generation: ctx.current_load_generation,
        finish_reason: report.finish_reason.clone(),
        finish_detail,
        prompt,
        context,
        decode,
        prefill,
        speculation,
        waits,
        page_faults,
        reliability,
    };

    (turn, summary, events)
}
