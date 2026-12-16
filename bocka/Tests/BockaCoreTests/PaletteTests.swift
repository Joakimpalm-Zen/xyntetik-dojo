import Testing
@testable import BockaCore

private let store = Store(items: [
    Item(id: "R", title: "r", kind: .project, project: "R", rank: 10, reviewed: true),
    Item(id: "R1", title: "Alpha work", kind: .segment, project: "R", parent: "R", rank: 10, reviewed: true),
    Item(id: "R2", title: "Beta", kind: .segment, project: "R", parent: "R", rank: 20, reviewed: true, body: "The alpha of it is here.\n"),
], notes: [Note(name: "01-alpha", title: "Alpha note", body: "Words about gamma.\n")])

private let actions = [
    PaletteEntry(target: .action("ready"), title: "Go to Ready", key: "⌘1"),
    PaletteEntry(target: .action("done"), title: "Set status: done", key: "D"),
]

@Suite struct SearchTests {
    @Test func theBodyIsSearchedAfterIDAndTitle() {
        #expect(store.search("alpha").map(\.id) == ["R1", "R2"])
    }

    @Test func notesAreSearchedByTitleAndBody() {
        #expect(store.searchNotes("gamma").map(\.name) == ["01-alpha"])
        #expect(store.searchNotes("alpha").map(\.name) == ["01-alpha"])
        #expect(store.searchNotes(" ").isEmpty)
    }
}

@Suite struct PaletteTests {
    @Test func noQueryIsTheActions() {
        #expect(Palette.results("  ", actions: actions, store: store) == actions)
    }

    @Test func everyWordMustBeInAnActionsTitle() {
        #expect(Palette.results("go ready", actions: actions, store: store).first?.target == .action("ready"))
        #expect(Palette.results("ready done", actions: actions, store: store).allSatisfy {
            if case .action = $0.target { return false } else { return true }
        })
    }

    @Test func actionsThenItemsThenNotes() {
        let targets = Palette.results("alpha", actions: actions + [PaletteEntry(target: .action("a"), title: "Alpha thing")], store: store).map(\.target)
        #expect(targets == [.action("a"), .item("R1"), .item("R2"), .note("01-alpha")])
    }

    @Test func theListIsCapped() {
        let many = (1...40).map { PaletteEntry(target: .action("\($0)"), title: "Thing \($0)") }
        #expect(Palette.results("thing", actions: many, store: store).count == Palette.limit)
    }
}

@Suite struct StatusKeyTests {
    @Test func everyStatusHasItsOwnKey() {
        #expect(Set(ItemStatus.allCases.map(\.key)).count == ItemStatus.allCases.count)
        for status in ItemStatus.allCases { #expect(ItemStatus.forKey(status.key) == status) }
        #expect(ItemStatus.forKey("z") == nil)
    }
}
