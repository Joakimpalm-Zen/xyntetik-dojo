import Foundation
import Testing
@testable import XHSCore

@Suite struct RunnerReadingsTests {
    private func reading(_ value: Double?, _ state: String = "measured", unit: String = "bytes") -> RunnerReadings.Measure {
        .init(value: value, unit: unit, at: "2026-01-01T00:00:00Z", source: "driver", state: state, reason: "no counter")
    }

    @Test func aMissingOrStaleReadingIsNeverShownAsLiveZero() {
        let then = Date(timeIntervalSince1970: 1767225661)
        #expect(reading(nil, "unavailable").text(at: then).contains("no counter"))
        #expect(reading(0, "unavailable").text(at: then).hasPrefix("Not available"))
        #expect(reading(0).text(at: then) == "0 B")
        #expect(reading(0, "estimated").text(at: then).contains("estimated"))
        #expect(reading(0, "stale").text(at: then).contains("61 s ago"))
        #expect(reading(10, "future-state").text(at: then).hasPrefix("Not available"))
    }

    @Test func aBarNeedsConsistentMeasurementsFromTheSameMemoryPool() throws {
        func meter(_ total: Double, _ used: RunnerReadings.Measure, _ other: Double, _ free: Double) -> RunnerMeter? {
            RunnerReadings.Bar(memory: "unified", device: nil, mode: "live", total: reading(total),
                               this_runner: used, other: reading(other), free: reading(free)).meter
        }
        let m = try #require(meter(16, reading(8), 4, 4))
        #expect(m.runner == 0.5)
        #expect(m.other == 0.25)
        #expect(meter(0, reading(0), 0, 0) == nil)
        #expect(meter(16, reading(8), 5, 4) == nil)
        #expect(meter(16, reading(8, "stale"), 4, 4) == nil)
        #expect(meter(16, reading(8, unit: "slots"), 4, 4) == nil)
        #expect(meter(16, reading(nil), 4, 4) == nil)
    }

    @Test func unifiedMemoryLabelsReclaimablePagesAsEstimates() throws {
        let bar = RunnerReadings.Bar(memory: "unified", device: nil, mode: "live", total: reading(16),
            this_runner: reading(8), other: reading(4, "estimated"), free: reading(4, "estimated"))
        let row = bar.row(at: Date())
        #expect(row.title.contains("free 4 B (estimated)"))
        #expect(row.meter?.runner == 0.5)
        #expect(row.meter?.other == 0.25)
    }

    @Test func watchStartsWithStatusAndReplacesOrRemovesTheWholeRecord() throws {
        var monitor = RunnerStatusState(id: "test")
        func frame(_ fields: [String: Any]) throws -> Data {
            var object = fields
            object["id"] = "test"
            object["schema"] = RunnerControl.schema
            return try JSONSerialization.data(withJSONObject: object)
        }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/telemetry.json"))
        let fixture = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var server = try #require((fixture["telemetry"] as? [[String: Any]])?.first)
        let id = try #require(server["instance_id"] as? String)
        let status = try frame(["ok": true, "result": ["supervisor": ["protocol": 1]]])
        try monitor.receive(status)
        #expect(monitor.readings?.telemetry.count == 0)
        try monitor.receive(frame(["event": "telemetry", "data": server]))
        server["name"] = "renamed"
        try monitor.receive(frame(["event": "telemetry", "data": server]))
        #expect(monitor.readings?.telemetry.map(\.name) == ["renamed"])
        #expect(throws: (any Error).self) { try monitor.receive(status) }
        #expect(throws: (any Error).self) { try monitor.receive(frame(["event": "telemetry", "data": ["name": "partial"]])) }
        #expect(monitor.readings?.telemetry.count == 1)
        try monitor.receive(frame(["event": "removed", "data": ["object": "telemetry", "id": id]]))
        #expect(monitor.readings?.telemetry.count == 0)
        var inline = RunnerStatusState(id: "test")
        try inline.receive(frame(["ok": true, "result": fixture]))
        #expect(inline.readings?.machine != nil)
        #expect(inline.readings?.telemetry.first?.instance_id == id)
    }

    @Test func diagnosticsFollowTurnsAndEventsWithoutFreeTextOrSessionData() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func first(_ key: String) throws -> [String: Any] {
            let data = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/\(key).json"))
            let fixture = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require((fixture[key] as? [[String: Any]])?.first)
        }
        var monitor = RunnerStatusState(id: "test")
        func feed(_ fields: [String: Any]) throws {
            var object = fields
            object["id"] = "test"
            object["schema"] = RunnerControl.schema
            try monitor.receive(JSONSerialization.data(withJSONObject: object))
        }
        try feed(["ok": true, "result": ["supervisor": ["protocol": 1]]])
        let turn = try first("turns")
        var event = try first("events")
        try feed(["event": "event", "data": event])
        try feed(["event": "turn", "data": turn])
        try feed(["event": "turn", "data": ["new": "shape"]])
        event["code"] = "low_confidence"
        try feed(["event": "event", "data": event])
        let snapshot = try #require(monitor.readings)
        #expect(snapshot.recent.map(\.kind) == ["event", "turn"])
        var card = RunnerLocal()
        card.readings = .live(snapshot)
        let text = card.diagnostics(at: Date())
        #expect(text.contains("low_confidence") && text.contains("deshi-1") && text.contains("tok/s"))
        for hidden in ["document_closed", "/items/3", "sess-alpha", "dojo-deshi-1-000042"] {
            #expect(!text.contains(hidden))
        }
        let id = try #require(event["event_id"] as? String)
        try feed(["event": "removed", "data": ["object": "event", "id": id]])
        #expect(monitor.readings?.recent.map(\.kind) == ["turn"])
        for n in (0..<30).reversed() {
            event["event_id"] = "e\(n)"
            event["at"] = String(format: "2026-12-19T13:00:%02d.000Z", n)
            try feed(["event": "event", "data": event])
        }
        #expect(monitor.readings?.recent.count == 24)
        #expect(monitor.readings?.recent.first?.id == "e29")
        #expect(monitor.readings?.recent.last?.id == "e6")
        card.readings = .failed("connection closed")
        #expect(!card.diagnostics(at: Date()).contains("low_confidence"))
    }

    @Test func aDownloadSurvivesWatchReconnectionAndOnlyFinishesAfterVerification() throws {
        var monitor = RunnerStatusState(id: "test")
        func feed(_ fields: [String: Any]) throws {
            var object = fields
            object["id"] = "test"
            object["schema"] = RunnerControl.schema
            try monitor.receive(JSONSerialization.data(withJSONObject: object))
        }
        let spec = "org/tiny:tiny"
        var pull: [String: Any] = ["operation_id":"pull1", "target":spec, "kind":"pull", "phase":"fetching"]
        try feed(["ok":true, "result":["supervisor":["protocol":1], "operations":[pull]] as [String: Any]])
        #expect(monitor.readings?.pulls.first?.target == spec)
        var card = RunnerLocal()
        card.choices = try RunnerLocalTests.decode(RunnerLocal.Choices.self, RunnerLocalTests.choicesJSON)
        card.choices?.catalog = [.init(spec: spec, files: ["tiny.gguf"], bytes: 100, architecture: "a", sparse: false)]
        func sync() {
            card.pulls = monitor.readings?.pulls ?? []
        }
        sync()
        #expect(card.candidates.isEmpty)
        #expect(card.view().studio.transfers.first?.fraction == nil)
        for n in [25, 100] {
            pull["progress"] = ["done_bytes":n, "total_bytes":100]
            try feed(["event":"operation", "data":pull])
            sync()
            #expect(card.view().studio.transfers.count == 1)
            #expect(card.view().studio.transfers.first?.fraction == Double(n)/100)
        }
        #expect(card.view().studio.transfers.first?.detail.contains("Verifying") == true)
        pull["phase"] = "failed"
        try feed(["event":"operation", "data":pull])
        sync()
        #expect(card.candidates.first?.spec == spec)
        try feed(["event":"removed", "data":["object":"operation", "id":"pull1"]])
        #expect(monitor.readings?.pulls.isEmpty == true)
    }

    @Test func staleCountsKeepTheirAgeButCannotAttributeLiveWork() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/telemetry.json"))
        let sample = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var server = try #require((sample["telemetry"] as? [[String: Any]])?.first)
        let request: [String: Any] = ["pane_name": "writer", "role": "helper", "open_since": "2026-01-01T00:00:00Z", "slot": 0]
        server["activity"] = ["panes": [request], "unclaimed_slots": 0]
        func titles() throws -> [String] {
            let frame = try JSONSerialization.data(withJSONObject: server)
            return try JSONDecoder().decode(RunnerReadings.Server.self, from: frame).rows(at: Date()).map(\.title)
        }
        let fresh = try titles()
        #expect(fresh.contains { $0.contains("writer · helper") && $0.contains("slot 0") })
        #expect(fresh.contains { $0.hasPrefix("Slot 0") })
        var slots = try #require(server["slots"] as? [String: [String: Any]])
        slots["busy"]?["state"] = "stale"
        server["slots"] = slots
        let stale = try titles()
        #expect(stale.contains { $0.contains("stale") })
        #expect(stale.contains { $0.contains("writer · helper") })
        #expect(!stale.contains { $0.lowercased().contains("slot 0") })
    }

    @Test func controllerFixtureShowsPlacementActivityAndMachine() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/telemetry.json"))
        let view = try JSONDecoder().decode(RunnerReadings.self, from: data)
        let rows = view.rows(at: Date())
        #expect(rows.contains { $0.title.contains("1 of 2 slots busy") })
        #expect(rows.contains { $0.title.contains("Reading the prompt") })
        #expect(rows.contains { $0.title.contains("VRAM") && $0.meter?.runner == 0.75 })
        #expect(rows.contains { $0.title.contains("84%") })
        #expect(rows.contains { $0.title.contains("memory activity 61%") })
        #expect(rows.contains { $0.title.contains("limit 180 W") })
        #expect(rows.contains { $0.title.contains("1 busy slot without a pane report") })
    }
}
