import Foundation

/// A snapshot for one server. Selection uses the supervisor's IDs, never a
/// row number that can change as new turns arrive. Do not retain free-form
/// event details, request or response bodies, or session identifiers.
struct RunnerHistory {
    typealias Measure = RunnerReadings.Measure
    typealias Row = RunnerRoles.Group
    typealias Button = RunnerRoles.Control

    struct Turn: Decodable, Sendable {
        struct Prompt: Decodable {
            struct Pin: Decodable { let tokens: UInt64 }
            let total_tokens, cached_tokens, evaluated_tokens, reused_share: Measure
            let reason_message, known_cause: String?
            let pinned: Pin?
        }
        struct Context: Decodable {
            struct Marker: Decodable { let code: String; let tokens: UInt64 }
            let window_tokens, used_tokens: Measure
            let markers: [Marker]
        }
        struct Decode: Decodable {
            let tokens, seconds, tok_s, ms_per_token: Measure
            let derived: [String]
        }
        struct Prefill: Decodable { let tokens, seconds, tok_s: Measure }
        struct Draft: Decodable {
            let source: String
            let drafted, accepted, rounds: UInt64
            let acceptance, tokens_per_step: Measure
            let derived: [String]
        }
        struct Waits: Decodable {
            let queue_s, tokenize_s, device_s, connection_s, first_visible_runner_s, first_visible_user_s: Measure
        }
        struct Reliability: Decodable {
            let reasoning_tokens, answer_tokens: Measure
            let events: [String]
        }
        let instance_id, endpoint_id, pane_name, role: String?
        let request_id, ended_at: String
        let load_generation: UInt64?
        let finish_reason, finish_detail: String?
        let prompt: Prompt
        let context: Context
        let decode: Decode
        let prefill: Prefill
        let speculation: Draft?
        let waits: Waits
        let reliability: Reliability
    }

    struct Event: Decodable, Sendable {
        let instance_id, endpoint_id, request_id, pane_name, role: String?
        let at, event_id, code, message, severity: String
        let held_by_harness: Bool?
    }

    let source: [String: String]
    let turns: [Turn]
    let events: [Event]

    init?(source: [String: String], turns: [Turn], events: [Event]) {
        let instance = source["instance_id"], endpoint = source["endpoint_id"]
        guard (instance == nil) != (endpoint == nil), !(instance ?? endpoint ?? "").isEmpty,
              turns.count <= 60, events.count <= 200,
              turns.allSatisfy({ $0.instance_id == instance && $0.endpoint_id == endpoint }),
              events.allSatisfy({ $0.instance_id == instance && $0.endpoint_id == endpoint }) else { return nil }
        self.source = source
        self.turns = turns
        self.events = events
    }

    @MainActor func rows(_ selection: [String: String] = [:], at now: Date) -> [Row] {
        let show = RunnerControl.shown
        let text = { (m: Measure) in m.text(at: now) }
        let all = Button("All turns", "browse")
        let controls = [all, Button("Events", "browse", ["events": "all"]), Button("Refresh", "history", source)]
        let name = show(source["name"] ?? "Runner")
        var rows = [Row(name + " · Recent activity", controls)]
        func eventRow(_ event: Event) -> Row {
            let title = [event.at, event.pane_name, event.role, event.severity, event.code].compactMap { $0 }.map(show)
            return Row(title.joined(separator: " · "), [Button("Open event", "browse", ["event": event.event_id])])
        }
        if let id = selection["event"], let event = events.first(where: { $0.event_id == id }) {
            var actions: [Button] = []
            if let request = event.request_id, turns.contains(where: { $0.request_id == request }) {
                actions.append(Button("Open turn", "browse", ["turn": request]))
            }
            rows.append(Row(show(event.code) + " · " + show(event.at) + " · " + show(event.message), actions))
            let held = event.held_by_harness.map { $0 ? "Harness held the answer." : "Harness did not hold the answer." }
            rows.append(Row(held ?? "No harness hold reported."))
            return rows
        }
        if selection["events"] != nil {
            if events.isEmpty { rows.append(Row("No recent events.")) }
            return rows + events.map(eventRow)
        }
        if let request = selection["turn"], let turn = turns.first(where: { $0.request_id == request }) {
            let prompt = turn.prompt, context = turn.context, waits = turn.waits, decode = turn.decode
            func meter(_ amount: Measure, _ total: Measure) -> RunnerMeter? {
                guard amount.state == "measured", total.state == "measured", amount.unit == "tokens", total.unit == "tokens",
                      let n = amount.value, let d = total.value, d > 0, n >= 0, n <= d else { return nil }
                return RunnerMeter(runner: n / d, other: 0)
            }
            let label = [turn.pane_name, turn.role, turn.ended_at, turn.finish_reason, turn.finish_detail]
            rows.append(Row(label.compactMap { $0 }.map(show).joined(separator: " · ")))
            rows.append(Row("Prompt · \(text(prompt.cached_tokens)) of \(text(prompt.total_tokens)) reused · \(text(prompt.evaluated_tokens)) newly read",
                            meter: meter(prompt.cached_tokens, prompt.total_tokens)))
            for reason in [prompt.reason_message, prompt.known_cause].compactMap({ $0 }) { rows.append(Row(show(reason))) }
            if let pin = prompt.pinned { rows.append(Row("Pinned context · \(pin.tokens) tokens")) }
            rows.append(Row("Context · \(text(context.used_tokens)) of \(text(context.window_tokens)) tokens",
                            meter: meter(context.used_tokens, context.window_tokens)))
            for marker in context.markers { rows.append(Row(show(marker.code) + " · \(marker.tokens) tokens")) }
            rows.append(Row("First output · \(text(waits.first_visible_user_s)) for the user · \(text(waits.first_visible_runner_s)) in Runner"))
            rows.append(Row("Queue \(text(waits.queue_s)) · tokenize \(text(waits.tokenize_s)) · device wait \(text(waits.device_s)) · connection \(text(waits.connection_s))"))
            rows.append(Row("Read · \(text(turn.prefill.tokens)) tokens in \(text(turn.prefill.seconds)) · \(text(turn.prefill.tok_s))"))
            let derived = decode.derived.contains("ms_per_token") ? " (derived)" : ""
            rows.append(Row("Decode · \(text(decode.tokens)) tokens in \(text(decode.seconds)) · \(text(decode.tok_s)) · \(text(decode.ms_per_token)) per token" + derived))
            rows.append(Row("Reasoning · \(text(turn.reliability.reasoning_tokens)) tokens · answer · \(text(turn.reliability.answer_tokens)) tokens"))
            if let d = turn.speculation {
                rows.append(Row(show(d.source) + " · \(d.accepted) of \(d.drafted) drafts accepted over \(d.rounds) rounds"))
                let derived = d.derived.contains("acceptance") ? " (derived)" : ""
                let step = d.derived.contains("tokens_per_step") ? " (derived)" : ""
                rows.append(Row("Acceptance \(text(d.acceptance))\(derived) · \(text(d.tokens_per_step)) tokens per step\(step)"))
            }
            for event in events where event.request_id == request { rows.append(eventRow(event)) }
            return rows
        }
        let pane = selection["pane"], role = selection["role"]
        if let filter = pane ?? role { rows.append(Row("Showing " + show(filter))) }
        var previous: UInt64?
        for turn in turns where (pane == nil || turn.pane_name == pane) && (role == nil || role == turn.role) {
            if let load = turn.load_generation, previous != load { rows.append(Row("Model load \(load)")) }
            previous = turn.load_generation
            var actions = [Button("Details", "browse", ["turn": turn.request_id])]
            if let name = turn.pane_name, pane == nil { actions.append(Button("This pane", "browse", ["pane": name])) }
            if let name = turn.role, role == nil { actions.append(Button("This role", "browse", ["role": name])) }
            let label = [turn.ended_at, turn.pane_name, turn.role].compactMap { $0 }.map(show).joined(separator: " · ")
            let speed = "read \(text(turn.prefill.tok_s)) · decode \(text(turn.decode.tok_s))"
            rows.append(Row(label + " · reused \(text(turn.prompt.reused_share)) · " + speed + " · first output \(text(turn.waits.first_visible_user_s))", actions))
        }
        if turns.isEmpty { rows.append(Row("No completed turns.")) }
        return rows
    }
}
