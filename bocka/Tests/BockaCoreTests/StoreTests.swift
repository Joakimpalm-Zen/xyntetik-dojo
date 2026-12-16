import Foundation
import Testing
@testable import BockaCore

@Suite struct StoreTests {
    private func item(_ id: String, parent: String? = "R", kind: ItemKind = .segment, mentions: [String] = []) -> Item {
        Item(id: id, title: id, kind: kind, project: "R", parent: parent, rank: 10, mentions: mentions)
    }

    private let root = Item(id: "R", title: "Website", kind: .project, project: "R", rank: 10)

    // The completed mirror. A closed item shows with the open ancestors that reach it; an
    // open branch with nothing closed under it does not show; the count is the done items only.
    @Test func theCompletedMirrorKeepsClosedItemsAndTheirPath() {
        func at(_ id: String, _ parent: String, _ status: ItemStatus) -> Item {
            Item(id: id, title: id, kind: .category, project: "R", parent: parent, rank: 10, status: status)
        }
        let store = Store(items: [root,
            at("R1", "R", .open), at("R1.1", "R1", .done), at("R1.2", "R1", .open),
            at("R2", "R", .open), at("R2.1", "R2", .open),
            at("R3", "R", .killed), at("R4", "R", .declined), at("R5", "R", .deferred)])
        #expect(store.completedChildren(of: "R").map(\.id) == ["R1", "R3", "R4", "R5"])
        #expect(store.completedChildren(of: "R1").map(\.id) == ["R1.1"])
        #expect(store.completedChildren(of: "R2").isEmpty)
        #expect(store.doneCount(project: "R") == 1)
        #expect(store.closedCount(project: "R") == 4)
        // the open outline is the other half: R2 shows there, R3 to R5 do not
        #expect(store.outlineChildren(of: "R", showClosed: false).map(\.id) == ["R1", "R2"])
    }

    @Test func aCleanStorePasses() {
        let result = Store(items: [root, item("R1"), item("R1.1", parent: "R1", kind: .category)]).check()
        #expect(result.errors.isEmpty)
        #expect(result.warnings.isEmpty)
    }

    @Test func aMissingParentIsAnError() {
        #expect(Store(items: [root, item("R1", parent: "R9")]).check().errors == ["R1: parent R9 does not exist"])
    }

    @Test func noParentOnAnItemIsAnError() {
        #expect(Store(items: [root, item("R1", parent: nil)]).check().errors == ["R1: no parent"])
    }

    @Test func aCycleIsAnError() {
        let errors = Store(items: [root, item("R1", parent: "R2"), item("R2", parent: "R1")]).check().errors
        #expect(errors.contains { $0.contains("parent cycle") })
    }

    @Test func aDuplicateIDIsAnError() {
        #expect(Store(items: [root, item("R1"), item("R1")]).check().errors == ["duplicate id R1"])
    }

    @Test func unresolvedMentionsAreCountedAndDoNotFail() {
        let result = Store(items: [root, item("R1", mentions: ["R9", "R"]), item("R2", mentions: ["R9", "R8"])]).check()
        #expect(result.errors.isEmpty)
        #expect(result.unresolved == ["R9": 2, "R8": 1])
        #expect(result.unresolvedMentionCount == 3)
    }

    @Test func aDanglingConflictOrHolderIsAnError() {
        var a = item("R1")
        a.conflictsWith = "R9"
        var b = item("R2")
        b.definedIn = "R8"
        let errors = Store(items: [root, a, b]).check().errors
        #expect(errors == ["R1: conflicts_with R9 does not exist", "R2: defined_in R8 does not exist"])
    }

    @Test func theFileNameAndFolderMustMatchTheItem() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items/S"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items/R"), withIntermediateDirectories: true)
        try Data(try root.rendered()).write(to: dir.appendingPathComponent("items/R/R.md"))
        try Data(try item("R1").rendered()).write(to: dir.appendingPathComponent("items/R/R2.md"))
        try Data(try item("R3").rendered()).write(to: dir.appendingPathComponent("items/S/R3.md"))
        try Data("not a file we wrote".utf8).write(to: dir.appendingPathComponent("items/R/R4.md"))
        let errors = try Store.load(dir).check().errors
        #expect(errors.contains("items/R/R2.md: the id is R1"))
        #expect(errors.contains("items/S/R3.md: project is R"))
        #expect(errors.contains { $0.hasPrefix("items/R/R4.md:") })
    }

    @Test func accountingCatchesAChangedBodyAGapAndAMissingTail() throws {
        let text = "# A\n\n## R1 - One\n\n- [ ] R1.1 B.\n"
        let source = Array(text.utf8)
        let result = try importing(text)
        #expect(Accounting.verify(store(of: result), source: source).passed)

        var changed = result
        changed.items[changed.items.firstIndex { $0.id == "R1.1" }!].body = "- [ ] R1.1 C.\n"
        #expect(!Accounting.verify(store(of: changed), source: source).passed)

        var gap = result
        gap.items.removeAll { $0.id == "R1" }
        #expect(!Accounting.verify(store(of: gap), source: source).passed)

        var tail = result
        tail.items.removeAll { $0.id == "R1.1" }
        #expect(!Accounting.verify(store(of: tail), source: source).passed)
    }

    @Test func treeQueriesFollowRankAndAncestry() throws {
        let result = try importing("## R1 - One\n\n- [ ] **R1.1 Alpha**\n  - [~] R1.1.1 Beta.\n- [x] R1.2 Gamma.\n")
        let store = store(of: result)
        #expect(store.children(of: "R1").map(\.id) == ["R1.1", "R1.2"])
        #expect(store.ancestors(of: "R1.1.1") == ["R", "R1", "R1.1"])
        #expect(store.openCount(project: "R") == 3)
        #expect(store.openCount(project: "D") == 0)
        #expect(store.search("beta").map(\.id) == ["R1.1.1"])
        #expect(store.search("R1.1").map(\.id) == ["R1.1", "R1.1.1"])
        #expect(store.search("  ").isEmpty)
    }
}

@Suite struct NoteLookupTests {
    private let store = Store(notes: [
        Note(name: "02-now-what-is-live", title: "NOW - what is live", body: "now\n"),
        Note(name: "05-order-of-work-website", title: "Order of work, website", body: "website\n"),
        Note(name: "13-order-of-work-handbook", title: "Order of work, handbook", body: "handbook\n"),
        Note(name: "14-laws-2026", title: "Laws produced by the lab", body: "laws\n"),
    ])

    private func names(_ query: String) -> [String] { store.notes(matching: query).map(\.name) }

    @Test func aNumberNamesOneNoteWithOrWithoutItsZero() {
        #expect(names("5") == ["05-order-of-work-website"])
        #expect(names("05") == ["05-order-of-work-website"])
        #expect(names("13") == ["13-order-of-work-handbook"])
        #expect(store.notes(matching: "5").first?.number == "05")
    }

    @Test func textMatchesTheTitleOrFileNameIgnoringCase() {
        #expect(names("now -") == ["02-now-what-is-live"])
        #expect(names("LAWS") == ["14-laws-2026"])
        #expect(names("order-of-work-handbook") == ["13-order-of-work-handbook"])
    }

    @Test func aNumberNoNoteHasFallsBackToText() {
        #expect(names("2026") == ["14-laws-2026"])
    }

    @Test func noneAndSeveralAreReturnedAsSuch() {
        #expect(names("nothing like this").isEmpty)
        #expect(names("   ").isEmpty)
        #expect(names("order of work").count == 2)
    }
}

@Suite struct BelowTests {
    private func item(_ id: String, _ kind: ItemKind, _ parent: String?, project: String = "R", status: ItemStatus = .open) -> Item {
        Item(id: id, title: id, kind: kind, project: project, parent: parent, rank: 10, status: status)
    }

    private var store: Store {
        Store(items: [
            item("R", .project, nil),
            item("S", .project, nil, project: "S"),
            item("R1", .segment, "R"),
            item("R1.1", .category, "R1"),
            item("R1.1.1", .assignment, "R1.1"),
            item("R1.1.2", .assignment, "R1.1", status: .partial),
            item("R1.1.2.1", .assignment, "R1.1.2", status: .done),
            item("R1.2", .category, "R1", status: .killed),
            item("R1.3", .category, "R1", status: .deferred),
            item("R2", .segment, "R", status: .done),
            item("R2.1", .category, "R2", status: .declined),
            item("R3", .category, "R"),
            item("S1", .segment, "S", project: "S"),
        ])
    }

    @Test func everyLevelCountsAndOnlyOpenAndPartialAreOpen() {
        #expect(store.below("R1") == Below(open: 3, total: 6, direct: 3))
        #expect(store.below("R1.1") == Below(open: 2, total: 3, direct: 2))
        #expect(store.below("R") == Below(open: 5, total: 10, direct: 3))
    }

    @Test func nothingBelowIsNil() {
        #expect(store.below("R1.1.1") == nil)
        #expect(store.below("R3") == nil)
        #expect(store.below("Z9") == nil)
    }

    @Test func aHeaderWithEverythingClosedReadsZero() {
        #expect(store.below("R2") == Below(open: 0, total: 1, direct: 1))
        #expect(store.below("R2")?.label(showClosed: false) == "0")
        #expect(store.below("R2")?.label(showClosed: true) == "0/1")
    }

    @Test func theLabelAndHelpRead() {
        let below = Below(open: 8, total: 14, direct: 5)
        #expect(below.label(showClosed: false) == "8")
        #expect(below.label(showClosed: true) == "8/14")
        #expect(below.help == "8 open of 14 items below this one (5 directly)")
        #expect(Below(open: 1, total: 1, direct: 1).help == "1 open of 1 item below this one (1 directly)")
    }

    private func relationHolds(_ store: Store, project: String) -> Bool {
        let sum = store.children(of: project).reduce(0) { total, child in
            total + (store.below(child.id)?.open ?? 0) + (child.status.isOpen ? 1 : 0)
        }
        return sum == store.openCount(project: project)
    }

    @Test func theCountersAddUpToTheProjectCount() {
        #expect(store.openCount(project: "R") == 5)
        #expect(relationHolds(store, project: "R"))
        #expect(relationHolds(store, project: "S"))
    }

    @Test func aMovedItemCountsWhereItNowIs() {
        var items = store.items
        for index in items.indices where items[index].id.hasPrefix("R1.1") {
            items[index].project = "S"
            if items[index].id == "R1.1" { items[index].parent = "S1" }
        }
        let moved = Store(items: items)
        #expect(moved.below("S1") == Below(open: 3, total: 4, direct: 1))
        #expect(moved.below("R1") == Below(open: 0, total: 2, direct: 2))
        #expect(relationHolds(moved, project: "R"))
        #expect(relationHolds(moved, project: "S"))
    }
}
