import Foundation
import Testing
@testable import BockaCore

private func entry(_ time: String, _ actor: String, _ ids: [String], op: String = "edit") -> LogEntry {
    LogEntry(time: time, actor: actor, op: op, ids: ids, changes: [])
}

private let store = Store(items: [
    Item(id: "R", title: "r", kind: .project, project: "R", rank: 10, reviewed: true),
    Item(id: "R1", title: "one", kind: .segment, project: "R", parent: "R", rank: 10, reviewed: true),
    Item(id: "R2", title: "two", kind: .segment, project: "R", parent: "R", rank: 20, reviewed: true),
])

@Suite struct OverviewTests {
    @Test func onlyWhatCameAfterTheLastLook() {
        let log = [entry("2026-11-05T20:00:00Z", "a", ["R1"]), entry("2026-11-05T10:00:00Z", "a", ["R2"])]
        #expect(Overview(log: log, since: "2026-11-05T12:00:00Z", store: store).changes.map(\.id) == ["R1"])
    }

    /// The log counts in seconds. Shown twice beats a change nobody saw.
    @Test func aChangeInTheSameSecondAsTheLookIsShown() {
        let log = [entry("2026-11-05T12:00:00Z", "a", ["R1"])]
        #expect(Overview(log: log, since: "2026-11-05T12:00:00Z", store: store).changes.map(\.id) == ["R1"])
    }

    @Test func withNoLastLookItIsTheLatest() {
        let log = [entry("2026-11-05T20:00:00Z", "a", ["R1"]), entry("2020-01-01T00:00:00Z", "a", ["R2"])]
        #expect(Overview(log: log, since: nil, store: store).changes.map(\.id) == ["R1", "R2"])
    }

    @Test func theOwnersOwnChangesAreNotNews() {
        let log = [entry("2026-11-05T20:00:00Z", Actor.app, ["R1"]), entry("2026-11-05T19:00:00Z", "a", ["R2"])]
        #expect(Overview(log: log, since: nil, store: store).changes.map(\.id) == ["R2"])
    }

    @Test func oneItemIsOneLineWithItsLatestEntry() {
        let log = [entry("2026-11-05T20:00:00Z", "b", ["R1"], op: "set_hold"), entry("2026-11-05T19:00:00Z", "a", ["R1"])]
        let change = Overview(log: log, since: nil, store: store).changes
        #expect(change.count == 1)
        #expect(change.first?.actor == "b")
        #expect(change.first?.operation == "set hold")
        #expect(change.first?.count == 2)
    }

    @Test func anItemNoLongerInThePlanIsLeftOut() {
        #expect(Overview(log: [entry("2026-11-05T20:00:00Z", "a", ["R9"])], since: nil, store: store).changes.isEmpty)
    }

    @Test func theListIsCappedAndCountsTheRest() {
        var items = [Item(id: "R", title: "r", kind: .project, project: "R", rank: 10, reviewed: true)]
        items += (1...35).map { Item(id: "R\($0)", title: "t", kind: .segment, project: "R", parent: "R", rank: $0, reviewed: true) }
        let log = (1...35).map { entry("2026-11-05T20:00:00Z", "a", ["R\($0)"]) }
        let overview = Overview(log: log, since: nil, store: Store(items: items))
        #expect(overview.changes.count == Overview.shownChanges)
        #expect(overview.more == 5)
    }
}

@Suite struct LastLookTests {
    private func config() -> BockaConfig {
        BockaConfig(dir: FileManager.default.temporaryDirectory.appendingPathComponent("bocka-look-\(UUID().uuidString)"))
    }

    @Test func noLookYet() {
        #expect(config().lastLook(at: URL(fileURLWithPath: "/plans/a")) == nil)
    }

    @Test func eachPlanHasItsOwnAndALaterLookReplaces() throws {
        let config = config()
        defer { try? FileManager.default.removeItem(at: config.dir) }
        let a = URL(fileURLWithPath: "/plans/a b"), b = URL(fileURLWithPath: "/plans/b")
        try config.setLastLook("2026-11-05T10:00:00Z", at: a)
        try config.setLastLook("2026-11-05T11:00:00Z", at: b)
        try config.setLastLook("2026-11-05T12:00:00Z", at: a)
        #expect(config.lastLook(at: a) == "2026-11-05T12:00:00Z")
        #expect(config.lastLook(at: b) == "2026-11-05T11:00:00Z")
    }
}
