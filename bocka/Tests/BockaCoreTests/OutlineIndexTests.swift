import Foundation
import Testing
@testable import BockaCore

/// The outline worked out once for a plan lists what the outline asked item by item listed.
@Suite struct OutlineIndexTests {
    private func item(_ id: String, _ parent: String?, _ status: ItemStatus = .open, rank: Int = 10) -> Item {
        Item(id: id, title: id, kind: parent == nil ? .project : .category, project: "R", parent: parent, rank: rank, status: status)
    }

    /// For every item, and for a parent that is no item, the index lists what the plan's own walk lists.
    private func same(_ store: Store) {
        let index = OutlineIndex(store)
        for id in store.items.map(\.id) + ["R", "nowhere", "gone"] {
            #expect(index.openChildren(of: id).map(\.id) == store.outlineChildren(of: id, showClosed: false).map(\.id), "open under \(id)")
            #expect(index.completedChildren(of: id).map(\.id) == store.completedChildren(of: id).map(\.id), "completed under \(id)")
        }
    }

    @Test func aWideSubtreeKeepsBreadthFirstOrderAndVisitsEachItemOnce() {
        let children = (1...4000).map { item("H\($0)", "H", rank: $0) }
        let store = Store(items: [item("H", "last"), item("last", "H1")] + children)
        let rows = store.subtree(of: "H")
        #expect(rows.map(\.id) == ["H"] + children.map(\.id) + ["last"])
    }

    @Test func aPlanOfEveryKindOfBranchIsListedAsBefore() {
        same(Store(items: [
            item("R", nil),
            // open with nothing under it, and open over closed work
            item("R1", "R", .partial), item("R2", "R"), item("R2.1", "R2", .done), item("R2.2", "R2", .killed, rank: 20),
            // closed over open work: on the path in both
            item("R3", "R", .done, rank: 30), item("R3.1", "R3"), item("R3.1.1", "R3.1", .declined),
            // closed all the way down, and closed of each kind
            item("R4", "R", .deferred, rank: 40), item("R4.1", "R4", .done),
            // deep, open at the bottom only
            item("R5", "R", .done, rank: 50), item("R5.1", "R5", .done), item("R5.1.1", "R5.1", .done), item("R5.1.1.1", "R5.1.1"),
            // a parent that is no item, and a cycle of parents beside the plan
            item("X1", "gone"), item("C1", "C2", .done), item("C2", "C1"),
        ]))
    }

    @Test func aLargeShuffledPlanIsListedAsBefore() {
        // the same plan every run: a small generator of its own
        var seed: UInt64 = 0x2545_F491_4F6C_DD1D
        func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }
        let statuses: [ItemStatus] = [.open, .open, .partial, .done, .killed, .declined, .deferred]
        var items = [item("R", nil)]
        for n in 1...600 {
            let parent = items[next(items.count)].id
            items.append(item("R\(n)", parent, statuses[next(statuses.count)], rank: next(5) * 10))
        }
        // and a few parents turned into cycles
        for _ in 0..<5 {
            let a = next(600) + 1, b = next(600) + 1
            items[a].parent = "R\(b)"
            items[b].parent = "R\(a)"
        }
        same(Store(items: items))
    }

    @Test func thePlansListsCarryTheOutline() {
        let store = Store(items: [item("R", nil), item("R1", "R"), item("R2", "R", .done)])
        let lists = PlanLists(store)
        #expect(lists.outline.openChildren(of: "R").map(\.id) == ["R1"])
        #expect(lists.outline.completedChildren(of: "R").map(\.id) == ["R2"])
    }
}
