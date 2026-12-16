import Foundation
import Testing
@testable import BockaCore

@Suite struct ReadyClaimTests {
    @Test func stalePickersSelectDifferentItemsAndRespectFilters() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ready-claim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        var maker = try testMutator(dir: dir)
        try maker.createProject("R", title: "Project")
        let a = try #require(maker.create(parent: "R", title: "First").createdID)
        let b = try #require(maker.create(parent: "R", title: "Second").createdID)
        let c = try #require(maker.create(parent: "R", title: "Unreviewed").createdID)
        try maker.edit(a, ItemEdit(runsOn: ["gpu"]))
        try maker.edit(c, ItemEdit(reviewed: false))
        var first = try testMutator(dir: dir)
        var stale = try testMutator(dir: dir)
        #expect(try first.claimReady(project: "R", runsOn: "cpu", as: "worker-a")?.summary.hasPrefix(b) == true)
        #expect(try stale.claimReady(project: "R", as: "worker-b")?.summary.hasPrefix(a) == true)
        #expect(try stale.claimReady(project: "R", as: "worker-c") == nil)
        #expect(try stale.claimReady(project: "R", unreviewed: true, as: "worker-c", ttl: "1h") != nil)
        #expect(try Store.load(dir).item(c)?.claimedBy == "worker-c")
        #expect(throws: MutationError.self) { try stale.claimReady(project: "NOPE", as: "worker") }
        #expect(throws: MutationError.self) { try stale.claimReady(as: "worker", ttl: "bad") }
    }
}
