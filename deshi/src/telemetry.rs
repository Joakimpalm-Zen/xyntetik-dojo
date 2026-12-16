use serde::{Deserialize, Serialize};

/// OpenAI-compatible usage payload returned by Xyntetik Runner and vLLM.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct Usage {
    #[serde(default)]
    pub prompt_tokens: u64,
    #[serde(default)]
    pub completion_tokens: u64,
    #[serde(default)]
    pub total_tokens: u64,
    #[serde(default)]
    pub prompt_tokens_details: Option<PromptTokensDetails>,
    #[serde(default)]
    pub completion_tokens_details: Option<CompletionTokensDetails>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct PromptTokensDetails {
    #[serde(default)]
    pub cached_tokens: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct CompletionTokensDetails {
    #[serde(default)]
    pub reasoning_tokens: u64,
}

/// Exact telemetry object emitted by Xyntetik Runner (`src/completion.c:telemetry_json`).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RunnerTelemetry {
    #[serde(default)]
    pub prompt_cached_tokens: u64,
    #[serde(default)]
    pub prompt_forked_tokens: u64,
    #[serde(default)]
    pub prompt_eval_tokens: u64,
    #[serde(default)]
    pub prefix_cache_saved_seconds: f64,
    #[serde(default)]
    pub generation_seconds: f64,
    #[serde(default)]
    pub generation_tok_s: f64,
    #[serde(default)]
    pub major_page_faults: u64,
    #[serde(default)]
    pub page_fault_counter: Option<String>,
    #[serde(default)]
    pub speculative: bool,
    #[serde(default)]
    pub finish_detail: Option<String>,
    #[serde(default)]
    pub fault: Option<String>,
    #[serde(default)]
    pub prompt_reuse: Option<String>,
    #[serde(default)]
    pub context: Option<ContextTelemetry>,
    #[serde(default)]
    pub timing: Option<RunnerTiming>,
    #[serde(default)]
    pub reasoning_budget: Option<ReasoningBudgetTelemetry>,
    #[serde(default)]
    pub loop_guard: Option<LoopGuardTelemetry>,
    #[serde(default)]
    pub speculation: Option<SpeculationTelemetry>,
    #[serde(default)]
    pub closure: Option<ClosureTelemetry>,
    #[serde(default)]
    pub repeated_tool_calls: Option<serde_json::Value>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ContextTelemetry {
    #[serde(default)]
    pub id: String,
    #[serde(default)]
    pub tokens: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct RunnerTiming {
    #[serde(default)]
    pub queue_seconds: f64,
    #[serde(default)]
    pub tokenize_seconds: f64,
    #[serde(default)]
    pub device_wait_seconds: f64,
    #[serde(default)]
    pub prefill_seconds: f64,
    #[serde(default)]
    pub prefill_tokens: u64,
    #[serde(default)]
    pub prefill_tok_s: f64,
    #[serde(default)]
    pub first_visible_seconds: Option<f64>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ReasoningBudgetTelemetry {
    #[serde(default)]
    pub max_tokens: u64,
    #[serde(default)]
    pub tokens: u64,
    #[serde(default)]
    pub forced_close: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct LoopGuardTelemetry {
    #[serde(default)]
    pub interventions: u64,
    #[serde(default)]
    pub ended_turn: bool,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SpeculationTelemetry {
    #[serde(default)]
    pub source: Option<String>,
    #[serde(default)]
    pub rounds: u64,
    #[serde(default)]
    pub drafted: u64,
    #[serde(default)]
    pub accepted: u64,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct ClosureTelemetry {
    #[serde(default)]
    pub fields: serde_json::Value,
}

impl ClosureTelemetry {
    /// Returns true only if Runner actually synthesized or truncated-and-completed any field
    /// values when closing a constrained tool call.
    ///
    /// Runner emits `{"synthesized": [], "completed": []}` whenever the closer only appended
    /// structural closing delimiters (e.g. `}` / `</tool_call>`) without altering any argument
    /// values. Return `false` in that case.
    pub fn has_synthesized_fields(&self) -> bool {
        match &self.fields {
            serde_json::Value::Null => false,
            serde_json::Value::Bool(b) => *b,
            serde_json::Value::Array(a) => !a.is_empty(),
            serde_json::Value::String(s) => !s.is_empty(),
            serde_json::Value::Object(m) => {
                if m.contains_key("synthesized") || m.contains_key("completed") {
                    let has_synth = m
                        .get("synthesized")
                        .and_then(serde_json::Value::as_array)
                        .map(|a| !a.is_empty())
                        .unwrap_or(false);
                    let has_comp = m
                        .get("completed")
                        .and_then(serde_json::Value::as_array)
                        .map(|a| !a.is_empty())
                        .unwrap_or(false);
                    return has_synth || has_comp;
                }
                m.values().any(|v| match v {
                    serde_json::Value::Null => false,
                    serde_json::Value::Bool(b) => *b,
                    serde_json::Value::Array(a) => !a.is_empty(),
                    serde_json::Value::String(s) => !s.is_empty(),
                    serde_json::Value::Object(o) => !o.is_empty(),
                    serde_json::Value::Number(_) => true,
                })
            }
            serde_json::Value::Number(_) => true,
        }
    }
}

/// Normalized metrics for a single LLM inference turn (works with both Runner and vLLM).
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct TurnMetrics {
    pub prompt_tokens: u64,
    pub cached_tokens: u64,
    pub eval_tokens: u64,
    pub reasoning_tokens: u64,
    pub completion_tokens: u64,
    pub prefill_seconds: f64,
    pub prefill_tok_s: f64,
    pub generation_seconds: f64,
    pub decode_tok_s: f64,
    pub first_visible_seconds: Option<f64>,
    pub wait_seconds: f64,
    pub wall_seconds: f64,
    pub tool_seconds: f64,
    pub prompt_reuse: Option<String>,
    pub finish_detail: Option<String>,
    pub reasoning_forced_close: bool,
    pub loop_guard_interventions: u64,
    pub closure_synthesized: bool,
    pub repeated_tool_calls: bool,
    pub paging_detected: bool,
    pub spec_drafted: u64,
    pub spec_accepted: u64,
}

impl TurnMetrics {
    pub fn from_turn(
        usage: Option<&Usage>,
        telemetry: Option<&RunnerTelemetry>,
        wall_seconds: f64,
        ttft_client_seconds: Option<f64>,
        reasoning_chars: usize,
        visible_chars: usize,
    ) -> Self {
        let mut m = Self {
            wall_seconds,
            first_visible_seconds: ttft_client_seconds,
            ..Default::default()
        };

        if let Some(u) = usage {
            m.prompt_tokens = u.prompt_tokens;
            m.completion_tokens = u.completion_tokens;
            if let Some(d) = &u.prompt_tokens_details {
                m.cached_tokens = d.cached_tokens;
            }
            if let Some(d) = &u.completion_tokens_details {
                m.reasoning_tokens = d.reasoning_tokens;
            }
        }

        if let Some(t) = telemetry {
            if t.prompt_cached_tokens > 0 {
                m.cached_tokens = t.prompt_cached_tokens;
            }
            m.eval_tokens = if t.prompt_eval_tokens > 0 {
                t.prompt_eval_tokens
            } else {
                m.prompt_tokens.saturating_sub(m.cached_tokens)
            };
            if m.prompt_tokens == 0 && (m.cached_tokens > 0 || m.eval_tokens > 0) {
                m.prompt_tokens = m.cached_tokens + m.eval_tokens;
            }
            if t.generation_seconds > 0.0 {
                m.generation_seconds = t.generation_seconds;
            }
            if t.generation_tok_s > 0.0 {
                m.decode_tok_s = t.generation_tok_s;
            }
            if let Some(timing) = &t.timing {
                m.prefill_seconds = timing.prefill_seconds;
                if timing.prefill_tok_s > 0.0 && timing.prefill_tokens > 0 {
                    m.prefill_tok_s = timing.prefill_tok_s;
                } else if timing.prefill_seconds > 0.0 && timing.prefill_tokens > 0 {
                    m.prefill_tok_s = timing.prefill_tokens as f64 / timing.prefill_seconds;
                }
                if timing.first_visible_seconds.is_some() {
                    m.first_visible_seconds = timing.first_visible_seconds;
                }
                m.wait_seconds = timing.queue_seconds + timing.device_wait_seconds;
            }
            m.paging_detected = t.major_page_faults > 0
                && t.page_fault_counter.as_deref() == Some("major");
            m.prompt_reuse = t.prompt_reuse.clone();
            m.finish_detail = t.finish_detail.clone();
            if let Some(rb) = &t.reasoning_budget {
                if rb.tokens > 0 {
                    m.reasoning_tokens = rb.tokens;
                }
                m.reasoning_forced_close = rb.forced_close;
            }
            if let Some(lg) = &t.loop_guard {
                m.loop_guard_interventions = lg.interventions;
            }
            if let Some(cl) = &t.closure {
                m.closure_synthesized = cl.has_synthesized_fields();
            }
            if let Some(rep) = &t.repeated_tool_calls {
                m.repeated_tool_calls = match rep {
                    serde_json::Value::Array(a) => !a.is_empty(),
                    serde_json::Value::Bool(b) => *b,
                    serde_json::Value::Null => false,
                    _ => true,
                };
            }
            if let Some(sp) = &t.speculation {
                m.spec_drafted = sp.drafted;
                m.spec_accepted = sp.accepted;
            }
        } else {
            m.eval_tokens = m.prompt_tokens.saturating_sub(m.cached_tokens);
        }

        // Fallbacks when talking to vLLM or a server that doesn't emit Runner's timings/reasoning split.
        if m.completion_tokens == 0 && (reasoning_chars > 0 || visible_chars > 0) {
            m.completion_tokens = estimate_tokens(reasoning_chars + visible_chars);
        }
        if m.reasoning_tokens == 0 && reasoning_chars > 0 {
            if visible_chars == 0 {
                m.reasoning_tokens = m.completion_tokens;
            } else {
                let est = estimate_tokens(reasoning_chars);
                m.reasoning_tokens = est.min(m.completion_tokens);
            }
        }
        if m.generation_seconds <= 0.0 {
            m.generation_seconds = wall_seconds.max(1e-6);
        }
        if m.decode_tok_s <= 0.0 && m.completion_tokens > 0 && m.generation_seconds > 0.0 {
            m.decode_tok_s = m.completion_tokens as f64 / m.generation_seconds;
        }
        m
    }

    pub fn cache_hit_pct(&self) -> f64 {
        if self.prompt_tokens == 0 {
            0.0
        } else {
            (self.cached_tokens as f64 / self.prompt_tokens as f64) * 100.0
        }
    }

    pub fn visible_tokens(&self) -> u64 {
        self.completion_tokens.saturating_sub(self.reasoning_tokens)
    }
}

/// Cumulative metrics across an entire harness session.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionMetrics {
    pub turns: u64,
    pub tool_calls: u64,
    pub prompt_tokens: u64,
    pub cached_tokens: u64,
    pub eval_tokens: u64,
    pub reasoning_tokens: u64,
    pub completion_tokens: u64,
    pub prefill_seconds: f64,
    pub generation_seconds: f64,
    pub tool_seconds: f64,
    pub wall_seconds: f64,
    pub last_prompt_tokens: u64,
    pub loop_guard_interventions: u64,
    pub reasoning_forced_closes: u64,
    pub closure_events: u64,
    pub spec_drafted: u64,
    pub spec_accepted: u64,
}

impl SessionMetrics {
    pub fn record_turn(&mut self, turn: &TurnMetrics) {
        self.record_turn_inner(turn, true);
    }

    /// Records an auxiliary turn (such as an ephemeral `explore` sub-turn or Tier-2
    /// compaction call) in cumulative session stats without overwriting the main
    /// conversation's `last_prompt_tokens`.
    pub fn record_aux_turn(&mut self, turn: &TurnMetrics) {
        self.record_turn_inner(turn, false);
    }

    fn record_turn_inner(&mut self, turn: &TurnMetrics, update_last_prompt: bool) {
        self.turns += 1;
        self.prompt_tokens += turn.prompt_tokens;
        self.cached_tokens += turn.cached_tokens;
        self.eval_tokens += turn.eval_tokens;
        self.reasoning_tokens += turn.reasoning_tokens;
        self.completion_tokens += turn.completion_tokens;
        self.prefill_seconds += turn.prefill_seconds;
        self.generation_seconds += turn.generation_seconds;
        self.tool_seconds += turn.tool_seconds;
        self.wall_seconds += turn.wall_seconds;
        if update_last_prompt && turn.prompt_tokens > 0 {
            self.last_prompt_tokens = turn.prompt_tokens;
        }
        self.loop_guard_interventions += turn.loop_guard_interventions;
        if turn.reasoning_forced_close {
            self.reasoning_forced_closes += 1;
        }
        if turn.closure_synthesized {
            self.closure_events += 1;
        }
        self.spec_drafted += turn.spec_drafted;
        self.spec_accepted += turn.spec_accepted;
    }

    pub fn add_tool_execution(&mut self, seconds: f64) {
        self.tool_calls += 1;
        self.tool_seconds += seconds;
    }

    pub fn total_tokens(&self) -> u64 {
        self.prompt_tokens + self.completion_tokens
    }

    pub fn avg_decode_tok_s(&self) -> f64 {
        if self.generation_seconds > 0.0 {
            self.completion_tokens as f64 / self.generation_seconds
        } else {
            0.0
        }
    }

    pub fn avg_prefill_tok_s(&self) -> f64 {
        if self.prefill_seconds > 0.0 && self.eval_tokens > 0 {
            self.eval_tokens as f64 / self.prefill_seconds
        } else {
            0.0
        }
    }

    pub fn cache_hit_pct(&self) -> f64 {
        if self.prompt_tokens == 0 {
            0.0
        } else {
            (self.cached_tokens as f64 / self.prompt_tokens as f64) * 100.0
        }
    }

    pub fn visible_tokens(&self) -> u64 {
        self.completion_tokens.saturating_sub(self.reasoning_tokens)
    }
}

pub fn estimate_tokens(chars: usize) -> u64 {
    if chars == 0 {
        0
    } else {
        (chars as u64).div_ceil(4)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_runner_telemetry_and_accumulates_session_totals() {
        let json = r#"{
            "prompt_cached_tokens": 1800,
            "prompt_forked_tokens": 0,
            "prompt_eval_tokens": 200,
            "prefix_cache_saved_seconds": 1.25,
            "generation_seconds": 4.0,
            "generation_tok_s": 62.5,
            "major_page_faults": 0,
            "speculative": true,
            "prompt_reuse": "extended",
            "reasoning_budget": { "max_tokens": 2048, "tokens": 150, "forced_close": false },
            "loop_guard": { "interventions": 1, "ended_turn": false },
            "timing": {
                "queue_seconds": 0.001,
                "tokenize_seconds": 0.004,
                "device_wait_seconds": 0.0,
                "prefill_seconds": 0.5,
                "prefill_tokens": 200,
                "prefill_tok_s": 400.0,
                "first_visible_seconds": 2.1
            },
            "speculation": { "source": "lookup", "rounds": 10, "drafted": 40, "accepted": 28 },
            "closure": { "fields": { "synthesized": ["/command"] } }
        }"#;
        let rt: RunnerTelemetry = serde_json::from_str(json).unwrap();
        let usage = Usage {
            prompt_tokens: 2000,
            completion_tokens: 250,
            total_tokens: 2250,
            prompt_tokens_details: Some(PromptTokensDetails { cached_tokens: 1800 }),
            completion_tokens_details: None,
        };

        let turn = TurnMetrics::from_turn(Some(&usage), Some(&rt), 4.6, Some(2.2), 600, 400);
        assert_eq!(turn.prompt_tokens, 2000);
        assert_eq!(turn.cached_tokens, 1800);
        assert_eq!(turn.eval_tokens, 200);
        assert_eq!(turn.reasoning_tokens, 150);
        assert_eq!(turn.visible_tokens(), 100);
        assert!((turn.decode_tok_s - 62.5).abs() < 1e-6);
        assert!((turn.prefill_tok_s - 400.0).abs() < 1e-6);
        assert!((turn.cache_hit_pct() - 90.0).abs() < 1e-6);
        assert!(turn.closure_synthesized);
        assert_eq!(turn.loop_guard_interventions, 1);

        let mut sess = SessionMetrics::default();
        sess.record_turn(&turn);
        assert_eq!(sess.turns, 1);
        assert_eq!(sess.total_tokens(), 2250);
        assert!((sess.avg_decode_tok_s() - 62.5).abs() < 1e-6);
        assert_eq!(sess.closure_events, 1);
    }

    #[test]
    fn falls_back_cleanly_for_vllm_without_runner_telemetry() {
        let usage = Usage {
            prompt_tokens: 1000,
            completion_tokens: 200,
            total_tokens: 1200,
            prompt_tokens_details: Some(PromptTokensDetails { cached_tokens: 600 }),
            completion_tokens_details: Some(CompletionTokensDetails { reasoning_tokens: 80 }),
        };
        let turn = TurnMetrics::from_turn(Some(&usage), None, 2.0, Some(0.4), 320, 480);
        assert_eq!(turn.cached_tokens, 600);
        assert_eq!(turn.eval_tokens, 400);
        assert_eq!(turn.reasoning_tokens, 80);
        assert_eq!(turn.visible_tokens(), 120);
        assert!((turn.decode_tok_s - 100.0).abs() < 1e-6);
    }

    #[test]
    fn empty_closure_synthesized_and_completed_arrays_do_not_trigger_guard() {
        let empty_closure: ClosureTelemetry = serde_json::from_str(
            r#"{ "closed": true, "model_bytes": 620, "closer_bytes": 30, "fields": { "synthesized": [], "completed": [] } }"#,
        )
        .unwrap();
        assert!(!empty_closure.has_synthesized_fields());

        let completed_closure: ClosureTelemetry = serde_json::from_str(
            r#"{ "fields": { "synthesized": [], "completed": ["/command"] } }"#,
        )
        .unwrap();
        assert!(completed_closure.has_synthesized_fields());

        let synthesized_closure: ClosureTelemetry = serde_json::from_str(
            r#"{ "fields": { "synthesized": ["/path"], "completed": [] } }"#,
        )
        .unwrap();
        assert!(synthesized_closure.has_synthesized_fields());

        let null_closure: ClosureTelemetry =
            serde_json::from_str(r#"{ "fields": null }"#).unwrap();
        assert!(!null_closure.has_synthesized_fields());
    }

    #[test]
    fn aux_turn_preserves_main_last_prompt_tokens() {
        let mut sess = SessionMetrics::default();
        let main_turn = TurnMetrics {
            prompt_tokens: 12_000,
            completion_tokens: 200,
            ..Default::default()
        };
        let explore_turn = TurnMetrics {
            prompt_tokens: 450,
            completion_tokens: 80,
            ..Default::default()
        };
        let compact_turn = TurnMetrics {
            prompt_tokens: 4_000,
            completion_tokens: 300,
            ..Default::default()
        };

        sess.record_turn(&main_turn);
        assert_eq!(sess.last_prompt_tokens, 12_000);

        sess.record_aux_turn(&explore_turn);
        sess.record_aux_turn(&compact_turn);
        assert_eq!(sess.last_prompt_tokens, 12_000);
        assert_eq!(sess.turns, 3);
        assert_eq!(sess.prompt_tokens, 16_450);
        assert_eq!(sess.completion_tokens, 580);
    }
}
