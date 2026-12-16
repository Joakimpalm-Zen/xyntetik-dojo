import Testing
@testable import BockaCore

private func plan(_ change: (inout [String: Item]) -> Void = { _ in }) -> Store {
    func make(_ id: String, _ kind: ItemKind, parent: String?, rank: Int) -> Item {
        Item(id: id, title: "t \(id)", kind: kind, project: "R", parent: parent, rank: rank, reviewed: true)
    }
    var items = [
        "R": make("R", .project, parent: nil, rank: 10),
        "R1": make("R1", .segment, parent: "R", rank: 10),
        "R1.1": make("R1.1", .category, parent: "R1", rank: 10),
        "R1.1.1": make("R1.1.1", .assignment, parent: "R1.1", rank: 10),
    ]
    change(&items)
    return Store(items: Array(items.values))
}

private func value(_ strip: DetailStrip, _ name: String) -> String? { strip.facts.first { $0.name == name }?.value }

@Suite struct DetailLayoutTests {
    @Test func theTextComesFirst() {
        #expect(DetailSection.allCases.first == .text)
        #expect(DetailSection.allCases.dropFirst().first == .strip)
    }

    @Test func rankProjectAndSizeAreNotInTheStrip() {
        let store = plan { $0["R1.1.1"]?.size = "M" }
        let names = store.detailStrip(of: store.item("R1.1.1")!).facts.map(\.name)
        #expect(names == ["Kind", "Status", "Ready", "Parent"])
    }

    @Test func emptyFactsAreLeftOut() {
        let store = plan {
            $0["R1.1.1"]?.repos = ["a", "b"]
            $0["R1.1.1"]?.closed = "2026-11-05"
        }
        let strip = store.detailStrip(of: store.item("R1.1.1")!)
        #expect(value(strip, "Repos") == "a, b")
        #expect(value(strip, "Closed") == "2026-11-05")
        #expect(value(strip, "Runs on") == nil)
    }

    @Test func anItemsOwnQuestionIsNotSaidTwice() {
        let store = plan { $0["R1.1.1"]?.ownerDecision = "Which of the two?" }
        let strip = store.detailStrip(of: store.item("R1.1.1")!)
        #expect(value(strip, "Ready") == "needs the owner")
        #expect(strip.lines.isEmpty)
    }

    @Test func anItemsOwnHoldIsNotSaidTwice() {
        let store = plan { $0["R1.1.1"]?.hold = "no box" }
        let strip = store.detailStrip(of: store.item("R1.1.1")!)
        #expect(value(strip, "Ready") == "held")
        #expect(strip.lines.isEmpty)
    }

    @Test func aContainerWithItsOwnHoldSaysHeldOnce() {
        let store = plan { $0["R1.1"]?.hold = "no box" }
        let strip = store.detailStrip(of: store.item("R1.1")!)
        #expect(value(strip, "Ready") == "has open work below it, starting with R1.1.1")
        #expect(value(strip, "Waiting") == "held")
        #expect(strip.lines.isEmpty)
    }

    @Test func aWaitFromAnAncestorKeepsItsText() {
        let held = plan { $0["R1.1"]?.hold = "no box" }
        let strip = held.detailStrip(of: held.item("R1.1.1")!)
        #expect(value(strip, "Ready") == "held by R1.1")
        #expect(strip.lines == ["held by R1.1: no box"])
        let asked = plan { $0["R1.1"]?.ownerDecision = "Which?" }
        #expect(asked.detailStrip(of: asked.item("R1.1.1")!).lines == ["needs the owner via R1.1: Which?"])
    }

    @Test func aBlockKeepsItsWholeReason() {
        let store = plan {
            $0["R1.2"] = Item(id: "R1.2", title: "x", kind: .category, project: "R", parent: "R1", rank: 20, reviewed: true)
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        #expect(value(store.detailStrip(of: store.item("R1.1.1")!), "Ready") == "blocked by R1.2, which is open")
    }

    @Test func emptyFieldsWaitToBeWanted() {
        let store = plan()
        let item = store.item("R1.1.1")!
        #expect(store.shownFields(of: item, wanted: []).isEmpty)
        #expect(store.hiddenFields(of: item, wanted: []) == DetailField.allCases)
        #expect(store.shownFields(of: item, wanted: [.hold]) == [.hold])
        #expect(!store.hiddenFields(of: item, wanted: [.hold]).contains(.hold))
    }

    @Test func aFieldWithAValueIsAlwaysShown() {
        let store = plan {
            $0["R1.1.1"]?.ownerAction = "Sign"
            $0["R1.1.1"]?.related = ["R1"]
        }
        #expect(store.shownFields(of: store.item("R1.1.1")!, wanted: []) == [.ownerAction, .related])
    }

    @Test func theProofWakeDateAndCheckAreFacts() {
        var item = Item(id: "R1", title: "One", kind: .segment, project: "R", parent: "R", rank: 10, status: .done)
        item.evidence = ["pr:633", "commit:b3e87703"]
        item.holdUntil = "2026-12-15"
        item.verified = "2026-11-10"
        let store = Store(items: [Item(id: "R", title: "Website", kind: .project, project: "R", rank: 10), item])
        let facts = Dictionary(uniqueKeysWithValues: store.detailStrip(of: item).facts.map { ($0.name, $0.value) })
        #expect(facts["Evidence"] == "pr:633, commit:b3e87703")
        #expect(facts["Wakes"] == "2026-12-15")
        #expect(facts["Verified"] == "2026-11-10, every 30d")
    }
}
