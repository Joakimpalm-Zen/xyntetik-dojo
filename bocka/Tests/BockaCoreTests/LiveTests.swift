import Foundation
import Testing
@testable import BockaCore

/// The live link with Dojo from Bocka's side: a pane's label for what it holds, Dojo's list of
/// panes, and what In progress says of a claim's pane. Without Dojo, nothing.
@Suite struct LiveTests {
    @Test func aLabelNamesWhatThePaneHoldsInFortyCharacters() {
        #expect(Live.label([]) == "")
        #expect(Live.label(["B11"]) == "B11")
        #expect(Live.label(["B11", "D15"]) == "B11, D15")
        let many = (1...12).map { "R6.45.\($0)" }
        let text = Live.label(many)
        #expect(text.count <= Live.labelLength, "\(text)")
        #expect(text.hasPrefix("R6.45.1, R6.45.2") && text.hasSuffix(" +\(12 - text.split(separator: ",").count)"), "\(text)")
        #expect(Live.label([String(repeating: "X", count: 50)]) == "+1")
    }

    struct Plan {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-live-\(UUID().uuidString)")
        var dir: URL { root.appendingPathComponent("plan") }

        init() throws {
            try StoreFolder.create(at: root.appendingPathComponent("plan"))
            var maker = try testMutator(dir: root.appendingPathComponent("plan"))
            try maker.createProject("T", title: "Test")
            for title in ["One", "Two", "Three"] { try maker.create(parent: "T", title: title) }
        }

        func writer(_ actor: String) throws -> Mutator { try testMutator(dir: dir, actor: actor) }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aPanesClaimsAreThoseStillHeldByWhoClaimedThere() throws {
        let plan = try Plan()
        defer { plan.remove() }
        let here = ClaimPlace(pane: "worker", machine: "m1")
        var lw = try plan.writer("worker")
        try lw.claim("T1", as: "worker", place: here)
        try lw.claim("T2", as: "worker", place: here)
        // Claimed from this pane for another worker: not this pane's work, so not on its label
        try lw.claim("T3", as: "helper", place: here)
        var places = Live.places(plan.dir)
        #expect(Live.claims(from: here, store: try Store.load(plan.dir), places: places) == ["T1", "T2"])
        #expect(places["T3"]?.claimant == "helper" && places["T3"]?.place == nil)
        try lw.release("T1")
        var other = try plan.writer("x")
        try other.claim("T1", as: "x")
        places = Live.places(plan.dir)
        #expect(Live.claims(from: here, store: try Store.load(plan.dir), places: places) == ["T2"])
        #expect(Live.claims(from: ClaimPlace(pane: "worker", machine: "m2"), store: try Store.load(plan.dir), places: places).isEmpty)
    }

    @Test func theLogIsReadOnlyWhereALineHoldsTheText() throws {
        let plan = try Plan()
        defer { plan.remove() }
        var lw = try plan.writer("worker")
        try lw.claim("T1", as: "worker", place: ClaimPlace(pane: "worker", machine: "m1"))
        let all = ChangeLog.read(plan.dir)
        let few = ChangeLog.read(plan.dir, containing: "\"claim_pane\"")
        #expect(all.count > few.count && few.count == 1 && few[0].op == "claim")
    }

    func liveFile(_ panes: [[String: Any]], pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString).json")
        try JSONSerialization.data(withJSONObject: ["pid": Int(pid), "started": "2026-11-10T12:00:00Z", "panes": panes]).write(to: url)
        return url
    }

    @Test func dojosListIsReadOnlyWhileItsWriterRuns() throws {
        let url = try liveFile([["name": "worker", "kind": "claude", "host": "", "state": "idle", "since": "2026-11-10T12:00:00Z", "label": "B11"]])
        defer { try? FileManager.default.removeItem(at: url) }
        let panes = try #require(LivePane.read(url))
        #expect(panes == [LivePane(name: "worker", state: "idle", since: ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z"), label: "B11")])
        #expect(LivePane.read(url, alive: { _ in false }) == nil)
        #expect(LivePane.read(url.appendingPathExtension("gone")) == nil)
        try Data("{".utf8).write(to: url)
        #expect(LivePane.read(url) == nil)
    }

    @Test func inProgressSaysWhereTheWorkIsAndFlagsWhatMayHaveStopped() {
        var item = Item(id: "T1", title: "One", kind: .assignment, project: "T", parent: "T", rank: 10)
        item.claimedBy = "worker"
        item.claimed = "2026-11-10"
        let places: [String: (claimant: String, place: ClaimPlace?)] = ["T1": ("worker", ClaimPlace(pane: "worker", machine: "m1"))]
        let now = ISO8601DateFormatter().date(from: "2026-11-10T12:20:00Z")!
        func status(_ state: String, sinceMinutes: Double = 0, panes: [LivePane]? = nil, machine: String = "m1") -> LiveStatus? {
            let list = panes ?? [LivePane(name: "worker", state: state, since: now.addingTimeInterval(-sinceMinutes * 60), label: "T1")]
            return LiveStatus.of(item, places: places, panes: list, machine: machine, now: now)
        }
        #expect(status("idle", sinceMinutes: 3) == LiveStatus(pane: "worker", state: "idle", text: "in worker, idle", flagged: false))
        #expect(status("idle", sinceMinutes: 20) == LiveStatus(pane: "worker", state: "idle", text: "in worker, idle 20m", flagged: true))
        #expect(status("idle", sinceMinutes: 75)?.text == "in worker, idle 1h 15m")
        #expect(status("running")?.text == "in worker, working" && status("running")?.flagged == false)
        #expect(status("prompt")?.text == "in worker, at a permission prompt")
        #expect(status("exited") == LiveStatus(pane: "worker", state: "exited", text: "worker has exited", flagged: true))
        #expect(status("idle", panes: [LivePane(name: "someone", state: "idle", since: nil, label: "")])
            == LiveStatus(pane: "worker", state: nil, text: "worker is not open in Dojo", flagged: true))
        // Nothing to say: no Dojo, another machine, another holder, or a claim made outside a pane
        #expect(LiveStatus.of(item, places: places, panes: nil, machine: "m1", now: now) == nil)
        #expect(status("idle", machine: "m2") == nil)
        var taken = item
        taken.claimedBy = "x"
        #expect(LiveStatus.of(taken, places: places, panes: [], machine: "m1", now: now) == nil)
        #expect(LiveStatus.of(item, places: ["T1": ("worker", nil)], panes: [], machine: "m1", now: now) == nil)
    }

    @Test func dojoLabelHandsTheTextToDojoAndNeverWaitsLong() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-label-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let record = dir.appendingPathComponent("record"), stub = dir.appendingPathComponent("dojo")
        try Data("#!/bin/sh\nprintf '%s|' \"$DOJO_LABEL_SOURCE\" \"$@\" >> \"\(record.path)\"\nprintf '\\n' >> \"\(record.path)\"\n".utf8).write(to: stub)
        let hangs = dir.appendingPathComponent("hangs")
        try Data("#!/bin/sh\nexec sleep 30\n".utf8).write(to: hangs)
        for file in [stub, hangs] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        #expect(DojoLabel.set("B11, D15", executable: stub.path))
        #expect(DojoLabel.set("", executable: stub.path))
        #expect(try String(contentsOf: record, encoding: .utf8) == "bocka|label|B11, D15|\nbocka|label|\n")
        let started = Date()
        #expect(!DojoLabel.set("x", executable: hangs.path, timeout: 0.3))
        #expect(Date().timeIntervalSince(started) < 3)
        #expect(!DojoLabel.set("x", executable: dir.appendingPathComponent("missing").path))
    }

    @Test func taskProgressFromLiveJsonAttachesToMatchingClaimAndClearsCleanly() throws {
        let url = try liveFile([
            [
                "name": "bee",
                "kind": "deshi",
                "host": "",
                "state": "running",
                "since": "2026-11-10T12:18:00Z",
                "label": "DH8.1.1",
                "progress": ["done": 2, "total": 4, "active": "Wire Bus.swift"],
            ],
            [
                "name": "owl",
                "kind": "deshi",
                "host": "",
                "state": "idle",
                "since": "2026-11-10T12:19:00Z",
                "label": "",
                "progress": ["done": 0, "total": 0],
            ],
        ])
        defer { try? FileManager.default.removeItem(at: url) }

        let panes = try #require(LivePane.read(url))
        #expect(panes.count == 2)
        #expect(panes[0].progress == LiveProgress(done: 2, total: 4, active: "Wire Bus.swift"))
        #expect(panes[1].progress == nil) // total == 0 is ignored / cleared

        var item = Item(id: "DH8.1.1", title: "Progress", kind: .assignment, project: "DH", parent: "DH8.1", rank: 10)
        item.claimedBy = "bee"
        item.claimed = "2026-11-10"
        let places: [String: (claimant: String, place: ClaimPlace?)] = [
            "DH8.1.1": ("bee", ClaimPlace(pane: "bee", machine: "m1")),
        ]
        let now = ISO8601DateFormatter().date(from: "2026-11-10T12:20:00Z")!

        let live = try #require(LiveStatus.of(item, places: places, panes: panes, machine: "m1", now: now))
        #expect(live.progress == LiveProgress(done: 2, total: 4, active: "Wire Bus.swift"))
        #expect(live.text == "in bee, working \u{00B7} 2/4 \u{00B7} Wire Bus.swift")
        #expect(!live.flagged)

        // When progress is cleared in live.json, LiveStatus reverts to plain working text.
        let clearedPanes = [LivePane(name: "bee", state: "running", since: now, label: "DH8.1.1", progress: nil)]
        let cleared = try #require(LiveStatus.of(item, places: places, panes: clearedPanes, machine: "m1", now: now))
        #expect(cleared.progress == nil)
        #expect(cleared.text == "in bee, working")

        // When pane exits, progress is dropped even if stale data existed on the pane struct.
        let exitedPanes = [LivePane(name: "bee", state: "exited", since: now, label: "DH8.1.1", progress: LiveProgress(done: 2, total: 4, active: "Stale"))]
        let exited = try #require(LiveStatus.of(item, places: places, panes: exitedPanes, machine: "m1", now: now))
        #expect(exited.progress == nil)
        #expect(exited.text == "bee has exited")
        #expect(exited.flagged)

        // Two-claim regression: when bee holds TWO active claims (A and B), progress is suppressed
        // on both issues so neither falsely displays the other's checklist.
        var itemB = Item(id: "DH8.1.2", title: "Second", kind: .assignment, project: "DH", parent: "DH8.1", rank: 20)
        itemB.claimedBy = "bee"
        itemB.claimed = "2026-11-10"
        let twoPlaces: [String: (claimant: String, place: ClaimPlace?)] = [
            "DH8.1.1": ("bee", ClaimPlace(pane: "bee", machine: "m1")),
            "DH8.1.2": ("bee", ClaimPlace(pane: "bee", machine: "m1")),
        ]
        let statusA = try #require(LiveStatus.of(item, places: twoPlaces, panes: panes, machine: "m1", now: now, claims: [item, itemB]))
        let statusB = try #require(LiveStatus.of(itemB, places: twoPlaces, panes: panes, machine: "m1", now: now, claims: [item, itemB]))
        #expect(statusA.progress == nil && statusA.text == "in bee, working")
        #expect(statusB.progress == nil && statusB.text == "in bee, working")
        // Also suppressed when claims list is omitted and `places` has two matching entries.
        #expect(LiveStatus.of(item, places: twoPlaces, panes: panes, machine: "m1", now: now)?.progress == nil)

        // Once item A is released (only item B remains in active claims), progress attaches unambiguously to B.
        let onlyB = try #require(LiveStatus.of(itemB, places: twoPlaces, panes: panes, machine: "m1", now: now, claims: [itemB]))
        #expect(onlyB.progress == LiveProgress(done: 2, total: 4, active: "Wire Bus.swift"))
        #expect(onlyB.text == "in bee, working \u{00B7} 2/4 \u{00B7} Wire Bus.swift")
    }
}
