import Foundation

/// Only these measurements can cross from a harness to the local supervisor.
/// The pane identity comes from the authenticated window, never from the hook.
struct RunnerTurn: Codable {
    let request_id: String
    let sent_at, first_visible_at, ended_at, finish_reason: String?
    let context_tokens: UInt64?
    let usage: Usage?
    let harness: Harness?
    let runner_telemetry: Engine?

    var tokensUsed: UInt64? {
        guard let engine = runner_telemetry, let cached = engine.prompt_cached_tokens, let evaluated = engine.prompt_eval_tokens,
              let produced = engine.generation_tokens ?? usage?.output_tokens ?? usage?.completion_tokens else { return nil }
        let (prompt, overflow) = cached.addingReportingOverflow(evaluated)
        let (total, tooLarge) = prompt.addingReportingOverflow(produced)
        return overflow || tooLarge ? nil : total
    }

    struct Usage: Codable {
        let completion_tokens, output_tokens: UInt64?
        struct Details: Codable { let reasoning_tokens: UInt64? }
        let output_tokens_details: Details?
    }
    struct Harness: Codable {
        let low_watermark_tokens, high_watermark_tokens, soft_budget_tokens, reserved_output_tokens: UInt64?
        let compaction_point_tokens, output_tokens, reasoning_tokens: UInt64?
        let compacted, cut_off, held_by_harness: Bool?
        let first_visible_seconds: Double?
    }
    struct Engine: Codable {
        let prompt_cached_tokens, prompt_forked_tokens, prompt_eval_tokens, generation_tokens, major_page_faults: UInt64?
        let generation_seconds, generation_tok_s: Double?
        let page_fault_counter, finish_detail, prompt_reuse: String?
        struct Timing: Codable {
            let queue_seconds, tokenize_seconds, device_wait_seconds, prefill_seconds, prefill_tok_s, first_visible_seconds: Double?
            let prefill_tokens: UInt64?
        }
        let timing: Timing?
        struct Budget: Codable { let max_tokens, tokens: UInt64?; let forced_close: Bool? }
        let reasoning_budget: Budget?
        struct Guard: Codable { let span, repeats, window, max_closes, interventions: UInt64?; let ended_turn: Bool? }
        let loop_guard: Guard?
        struct Decision: Codable {
            let confirm_below, min_chosen_prob, min_margin: Double?
            let decisions, at_token: UInt64?
            let needs_confirmation: Bool?
        }
        let decision: Decision?
        let speculative: Bool?
        struct Draft: Codable { let source: String?; let rounds, drafted, accepted: UInt64? }
        let speculation: Draft?
    }

    /// Do not forward arbitrary text even in a field normally used for a short code.
    static func filtered(_ value: Any?) -> Data? {
        guard let object = value as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object),
              data.count <= 32768, let turn = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        func code(_ string: String) -> Bool {
            (1...64).contains(string.utf8.count) && string.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
            }
        }
        let metrics = turn.runner_telemetry
        let codes = [turn.finish_reason, metrics?.page_fault_counter, metrics?.finish_detail, metrics?.prompt_reuse,
                     metrics?.speculation?.source]
        guard code(turn.request_id), codes.compactMap({ $0 }).allSatisfy(code) else { return nil }
        for time in [turn.sent_at, turn.first_visible_at, turn.ended_at].compactMap({ $0 }) {
            guard time.utf8.count <= 40, time.utf8.allSatisfy({ (48...57).contains($0) || [43,45,46,58,84,90].contains($0) }),
                  time.contains("T") else { return nil }
        }
        return try? JSONEncoder().encode(turn)
    }
}
