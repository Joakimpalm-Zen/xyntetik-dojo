import Foundation
import Testing
@testable import XHSCore

@Suite struct RunnerHistoryTests {
    private func fixture(_ key: String) throws -> [[String: Any]] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/\(key).json"))
        let data = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        return try #require(data[key] as? [[String: Any]])
    }

    private func makePage() throws -> RunnerHistory {
        var turn = try #require(fixture("turns").first)
        let instance = try #require(turn["instance_id"] as? String)
        var events = try fixture("events")
        events[0]["held_by_harness"] = true
        events[1]["held_by_harness"] = false
        turn["session_id"] = "excluded-session"
        turn["answer"] = "excluded-content"
        var second = turn
        second["request_id"] = "another"
        second["pane_name"] = "different"
        second["role"] = "helper"
        second["load_generation"] = 2
        let parsed = try JSONDecoder().decode([RunnerHistory.Turn].self, from: JSONSerialization.data(withJSONObject: [second, turn]))
        let signals = try JSONDecoder().decode([RunnerHistory.Event].self, from: JSONSerialization.data(withJSONObject: events))
        let source = ["instance_id": instance]
        #expect(RunnerHistory(source: ["endpoint_id": instance], turns: parsed, events: signals) == nil)
        #expect(RunnerHistory(source: source, turns: Array(repeating: parsed[0], count: 61), events: []) == nil)
        return try #require(RunnerHistory(source: source, turns: parsed, events: signals))
    }

    @Test @MainActor func theSameSnapshotFiltersByPaneOrRoleAndExplainsTheSelectedTurn() throws {
        let page = try makePage()
        let list = page.rows(at: Date())
        #expect(list.filter { $0.title.hasPrefix("Model load") }.count == 2)
        let first = try #require(list.first { $0.title.contains("deshi-1") })
        #expect(first.title.contains("92.2%"))
        #expect(first.title.contains("31 tok/s"))
        for op in ["This role", "This pane"] {
            let filter = try #require(first.actions.first { $0.title == op })
            let filtered = page.rows(filter.params, at: Date())
            #expect(filtered.contains { $0.title == first.title })
            #expect(!filtered.contains { $0.title.contains("different") })
        }
        let details = page.rows(try #require(first.actions.first).params, at: Date())
        let labels = details.map(\.title).joined(separator: "\n")
        #expect(labels.contains("38000 of 41200 reused"))
        #expect(labels.contains("63.14 s for the user"))
        #expect(labels.contains("63.1 s in Runner"))
        #expect(labels.contains("ms per token (derived)"))
        #expect(labels.contains("1376 of 2292"))
        #expect(!labels.contains("excluded-"))
        #expect(details.compactMap(\.meter).count == 2)
        let linked = try #require(details.flatMap(\.actions).first { $0.title == "Open event" })
        let signal = page.rows(linked.params, at: Date())
        #expect(signal.contains { $0.title.contains("budget_closed") })
        #expect(signal.contains { $0.title == "No harness hold reported." })
        #expect(signal.flatMap(\.actions).contains { $0.title == "Open turn" })
    }

    @Test @MainActor func eventsDistinguishAConfirmedHoldFromAWarningAndAnUnknown() throws {
        let page = try makePage()
        let signals = page.rows(["events": "all"], at: Date()).flatMap(\.actions).filter { $0.title == "Open event" }
        #expect(signals.count == 3)
        let states = signals.compactMap { page.rows($0.params, at: Date()).last?.title }
        #expect(states == ["Harness held the answer.", "Harness did not hold the answer.", "No harness hold reported."])
    }
}
