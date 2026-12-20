import Foundation

extension RunnerReadings {
    /// Keep a bounded, newest-first view of the supervisor's replay and live updates.
    /// Keep identifiers for replacement/removal only. Never copy free-form event
    /// messages, transcripts, or session identifiers into the display.
    struct Trace: Sendable {
        let kind, id, at, line: String

        static func turn(_ t: RunnerHistory.Turn) -> Self {
            var fields = [t.pane_name ?? t.role ?? "Turn", t.instance_id ?? t.endpoint_id ?? "Runner"]
            let now = Date()
            for (label, measure) in [("prompt", t.prompt.total_tokens), ("cached", t.prompt.reused_share),
                                     ("prefill", t.prefill.tok_s), ("generated", t.decode.tokens),
                                     ("decode", t.decode.tok_s), ("first token", t.waits.first_visible_runner_s)]
            where measure.value != nil && ["measured", "estimated"].contains(measure.state) {
                fields.append(label + " " + measure.text(at: now))
            }
            if let finish = t.finish_reason { fields.append(finish) }
            return Self(kind: "turn", id: t.request_id, at: t.ended_at, line: fields.map(RunnerControl.shown).joined(separator: " · "))
        }

        static func event(_ e: RunnerHistory.Event) -> Self {
            let fields = [e.severity, e.code, e.pane_name, e.instance_id ?? e.endpoint_id].compactMap { $0 }
            return Self(kind: "event", id: e.event_id, at: e.at, line: fields.map(RunnerControl.shown).joined(separator: " · "))
        }
    }

    mutating func record(_ entry: Trace) {
        guard !entry.id.isEmpty else { return }
        recent.removeAll { $0.kind == entry.kind && $0.id == entry.id }
        let index = recent.firstIndex { $0.at <= entry.at } ?? recent.endIndex
        recent.insert(entry, at: index)
        if recent.count > 24 { recent.removeLast() }
    }

    func diagnostics(at now: Date) -> String {
        var lines = rows(at: now).map(\.title)
        if !recent.isEmpty {
            lines.append("\nRecent activity · newest first")
            for item in recent { lines.append(RunnerControl.shown(item.at) + "  " + item.line) }
        }
        return lines.joined(separator: "\n")
    }
}

extension RunnerLocal {
    func diagnostics(at now: Date) -> String {
        switch readings {
        case .live(let snapshot): return snapshot.diagnostics(at: now)
        case .asking: return "Waiting for Runner telemetry…"
        case .failed(let reason): return "Telemetry disconnected · " + RunnerControl.shown(reason)
        case .none, .once: return "No live connection. Refresh to check for a running controller."
        }
    }
}
