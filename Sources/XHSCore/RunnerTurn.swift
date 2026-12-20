import Foundation

/// Only these measurements can cross from a harness to the local supervisor.
/// The pane identity comes from the authenticated window, never from the hook.
struct RunnerTurn: Codable {
    let request_id: String
    var run_id, session_id: String?
    let sent_at, first_visible_at, ended_at, finish_reason: String?
    let context_tokens: UInt64?
    let usage: Usage?
    let harness: Harness?
    var runner_telemetry: Engine?

    var tokensUsed: UInt64? {
        guard harness?.cut_off != true else { return nil }
        guard let engine = runner_telemetry, let cached = engine.prompt_cached_tokens, let evaluated = engine.prompt_eval_tokens,
              let produced = engine.generation_tokens ?? usage?.output_tokens ?? usage?.completion_tokens else { return context_tokens }
        let (prompt, overflow) = cached.addingReportingOverflow(evaluated)
        let (total, tooLarge) = prompt.addingReportingOverflow(produced)
        return overflow || tooLarge ? context_tokens : total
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
        struct Pin: Codable { let id: String; let tokens: UInt64 }
        struct Closure: Codable {
            struct Fields: Codable { let synthesized, completed: [String] }
            let fields: Fields?
        }
        var context: Pin?
        var closure: Closure?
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
    static func filtered(_ value: Any?, excluding tokens: [String] = []) -> Data? {
        guard let object = value as? [String: Any], let data = try? JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes),
              data.count <= 65536, var turn = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        func safe(_ string: String) -> Bool {
            !tokens.contains { !$0.isEmpty && string.contains($0) } && Redact.apply(string, tokens: []).count == 0
        }
        func code(_ string: String, limit: Int = 64) -> Bool {
            (1...limit).contains(string.utf8.count) && safe(string) && string.utf8.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 58, 95].contains($0)
            }
        }
        // Correlation and document field names stay in the local supervisor.
        // A bad optional field must not lose the request's end.
        if let run = turn.run_id, !code(run, limit: 128) { turn.run_id = nil }
        if let session = turn.session_id, !code(session, limit: 128) { turn.session_id = nil }
        if let pin = turn.runner_telemetry?.context, !code(pin.id) { turn.runner_telemetry?.context = nil }
        if let fields = turn.runner_telemetry?.closure?.fields {
            func clean(_ names: [String]) -> [String] {
                names.prefix(128).filter { name in
                    guard (1...128).contains(name.utf8.count), safe(name) else { return false }
                    return name.utf8.allSatisfy {
                        (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 47, 95, 126].contains($0)
                    }
                }
            }
            turn.runner_telemetry?.closure = .init(fields: .init(synthesized: clean(fields.synthesized), completed: clean(fields.completed)))
        }
        let metrics = turn.runner_telemetry
        let codes = [turn.finish_reason, metrics?.page_fault_counter, metrics?.finish_detail, metrics?.prompt_reuse,
                     metrics?.speculation?.source]
        guard code(turn.request_id), codes.compactMap({ $0 }).allSatisfy({ code($0) }) else { return nil }
        for time in [turn.sent_at, turn.first_visible_at, turn.ended_at].compactMap({ $0 }) {
            guard time.utf8.count <= 40, time.utf8.allSatisfy({ (48...57).contains($0) || [43,45,46,58,84,90].contains($0) }),
                  time.contains("T") else { return nil }
        }
        return try? JSONEncoder().encode(turn)
    }
}
