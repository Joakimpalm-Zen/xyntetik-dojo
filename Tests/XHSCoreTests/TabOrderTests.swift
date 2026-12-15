import Testing
@testable import XHSCore

@Suite struct TabOrderTests {
    @Test func tabsCycleThroughTheOverview() {
        let panes = ["a", "b", "c"]
        #expect(TabOrder.next(after: nil, in: panes) == "a")
        #expect(TabOrder.next(after: "a", in: panes) == "b")
        #expect(TabOrder.next(after: "c", in: panes) == nil)
        #expect(TabOrder.previous(before: nil, in: panes) == "c")
        #expect(TabOrder.previous(before: "a", in: panes) == nil)
        #expect(TabOrder.previous(before: "c", in: panes) == "b")
    }

    @Test func aClosedTabLeadsToTheOverviewOrTheFirstPane() {
        #expect(TabOrder.next(after: "gone", in: ["a"]) == "a")
        #expect(TabOrder.previous(before: "gone", in: ["a"]) == "a")
        #expect(TabOrder.next(after: nil as String?, in: []) == nil)
    }
}

/// What the window shows is a value of its own: the plan, the Runner, every pane, or one pane.
@Suite struct ShownTests {
    private typealias Tab = Shown<String>

    @Test func theStripHoldsTheFixedTabsThenATabForEachPane() {
        #expect(TabOrder.strip([Tab.all], panes: ["a", "b"]) == [.all, .pane("a"), .pane("b")])
        #expect(TabOrder.strip([Tab.bocka, .runner, .all], panes: ["a"]) == [.bocka, .runner, .all, .pane("a")])
        #expect(TabOrder.strip([Tab.all], panes: []) == [.all])
    }

    /// With All as the only fixed tab, a step goes where it went before there was a value for it.
    @Test func aStepGoesRoundTheStripAsItDidThroughTheOverview() {
        let panes = ["a", "b", "c"]
        let strip = TabOrder.strip([Tab.all], panes: panes)
        func pane(_ id: String?) -> Tab { id.map { .pane($0) } ?? .all }
        for current in [nil, "a", "b", "c", "gone"] as [String?] {
            #expect(TabOrder.step(1, from: pane(current), in: strip) == pane(TabOrder.next(after: current, in: panes)), "after \(current ?? "All")")
            #expect(TabOrder.step(-1, from: pane(current), in: strip) == pane(TabOrder.previous(before: current, in: panes)), "before \(current ?? "All")")
        }
        #expect(TabOrder.step(1, from: Tab.all, in: TabOrder.strip([Tab.all], panes: [])) == .all)
        #expect(TabOrder.step(1, from: Tab.all, in: []) == .all)
    }

    @Test func aStepGoesThroughThePlanAndTheRunnerWhenTheStripHasThem() {
        let strip = TabOrder.strip([Tab.bocka, .runner, .all], panes: ["a", "b"])
        #expect(TabOrder.step(1, from: .bocka, in: strip) == .runner)
        #expect(TabOrder.step(1, from: .runner, in: strip) == .all)
        #expect(TabOrder.step(1, from: .all, in: strip) == .pane("a"))
        #expect(TabOrder.step(1, from: .pane("b"), in: strip) == .bocka)
        #expect(TabOrder.step(-1, from: .bocka, in: strip) == .pane("b"))
        #expect(TabOrder.step(-1, from: .all, in: strip) == .runner)
        #expect(TabOrder.step(2, from: .pane("b"), in: strip) == .runner)
        // a tab that is gone counts as All
        #expect(TabOrder.step(1, from: .pane("gone"), in: strip) == .pane("a"))
        #expect(TabOrder.step(-1, from: .pane("gone"), in: strip) == .runner)
    }

    @Test func whichPanesCanBeSeen() {
        #expect(Tab.all.shows("a") && Tab.all.shows("b"))
        #expect(Tab.pane("a").shows("a") && !Tab.pane("a").shows("b"))
        #expect(!Tab.bocka.shows("a") && !Tab.runner.shows("a"))
        #expect(Tab.pane("a").pane == "a" && Tab.all.pane == nil && Tab.bocka.pane == nil)
    }

    /// Asked of the value, a notification is decided as it was when no pane meant All.
    @Test func aNotificationIsForAPaneThatCannotBeSeen() {
        for active in [true, false] {
            for shown in [nil, "a", "b"] as [String?] {
                let tab: Tab = shown.map { .pane($0) } ?? .all
                #expect(Seen.notifies(active: active, shown: tab, pane: "a") == Seen.notifies(active: active, shown: shown, pane: "a"), "\(active) \(shown ?? "All")")
            }
            // on the plan's tab no pane is seen, so its turn is told
            #expect(Seen.notifies(active: active, shown: Tab.bocka, pane: "a"))
        }
    }
}

@Suite struct KeysAfterCloseTests {
    @Test func thePaneThatTakesThePlaceGetsTheKeys() {
        #expect(TabOrder.heir(of: 1, among: 3) == 1)
        #expect(TabOrder.heir(of: 0, among: 2) == 0)
    }

    @Test func theLastPaneHandsBack() {
        #expect(TabOrder.heir(of: 2, among: 2) == 1)
    }

    @Test func noPaneLeftTakesNothing() {
        #expect(TabOrder.heir(of: 0, among: 0) == nil)
    }
}
