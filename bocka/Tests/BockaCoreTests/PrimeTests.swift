import Foundation
import Testing
@testable import BockaCore

/// `bocka prime --as <name>`, the brief an agent's session starts with: its claims, the next
/// ready items it may take, and Bocka's own rules for working an item. Short enough for a hook.
@Suite struct PrimeTests {
    private let root = Item(id: "R", title: "Website", kind: .project, project: "R", rank: 10)
    private func task(_ id: String, rank: Int, claimedBy: String? = nil, runsOn: [String] = [], markers: [String] = []) -> Item {
        var item = Item(id: id, title: "Task \(id)", kind: .assignment, project: "R", parent: "R", rank: rank,
                        size: "S", markers: markers, runsOn: runsOn, reviewed: true)
        item.claimedBy = claimedBy
        item.claimed = claimedBy.map { _ in "2026-11-09" }
        return item
    }

    private var store: Store {
        Store(items: [root,
                      task("R1", rank: 10, claimedBy: "laptop"),
                      task("R2", rank: 20, claimedBy: "helper"),
                      task("R3", rank: 30),
                      task("R4", rank: 40, runsOn: ["windows"]),
                      task("R5", rank: 50, runsOn: ["laptop"]),
                      task("R6", rank: 60), task("R7", rank: 70)])
    }

    @Test func itListsTheAgentsOwnClaimsOnly() {
        let text = Prime.brief(store, name: "laptop", limit: 5)
        #expect(text.contains("Claimed by you (1)"))
        #expect(text.contains("R1 ") && !text.contains("R2 "))
    }

    @Test func itListsWhatTheAgentMayTakeNext() {
        let text = Prime.brief(store, name: "laptop", limit: 2)
        // R4 runs on another machine; R5 names this agent; the limit holds and says how many more
        #expect(text.contains("Ready for you (2 of 4)"))
        #expect(text.contains("R3 ") && text.contains("R5 ") && !text.contains("R4 ") && !text.contains("R6 "))
    }

    @Test func itCarriesTheRulesWithTheAgentsName() {
        let text = Prime.brief(store, name: "laptop", limit: 5)
        #expect(text.contains("bocka claim ID --as laptop"))
        #expect(text.contains("bocka release ID --as laptop"))
        #expect(text.contains("owner_decision="))
    }

    @Test func itIsShortEnoughForAHook() {
        let many = Store(items: [root] + (1...60).map { task("R\($0)", rank: $0 * 10, claimedBy: $0 <= 20 ? "laptop" : nil) })
        let text = Prime.brief(many, name: "laptop", limit: 5)
        #expect(text.split(separator: "\n").count <= 40, "\(text.split(separator: "\n").count) lines")
        #expect(text.contains("Claimed by you (20)") && text.contains("more: bocka active"))
    }

    @Test func aClaimThatCannotGoOnSaysWhyOnOneLine() {
        var held = task("R9", rank: 90, claimedBy: "laptop")
        held.hold = String(repeating: "waiting on the lab ", count: 20)
        let text = Prime.brief(Store(items: [root, held]), name: "laptop", limit: 5)
        let line = text.split(separator: "\n").first { $0.contains("R9 ") }.map(String.init) ?? ""
        #expect(line.contains("NOT WORKABLE"))
        #expect(line.count < 200 && line.hasSuffix("\u{2026}"), "\(line.count): \(line)")
    }

    @Test func noNameIsSaidRatherThanGuessed() {
        let text = Prime.brief(store, name: "cli", limit: 5)
        #expect(text.contains("--as"))
        #expect(!text.contains("Claimed by you"))
    }
}
