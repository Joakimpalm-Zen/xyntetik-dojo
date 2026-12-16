import Testing
@testable import BockaCore

@Suite struct DisplayTests {
    private func shown(_ body: String, imported: Bool = true) -> [BodyBlock] {
        var item = Item(id: "R5.5", title: "t", kind: .category, project: "R", rank: 10)
        item.body = body
        if imported { item.sourceLines = LineSpan(start: 1, end: 1) }
        return BodyDisplay.blocks(of: item)
    }

    @Test func hardLineBreaksAreJoinedAndParagraphsKept() {
        let blocks = BodyDisplay.blocks(in: "One line\n  and its tail\nand more.\n\nSecond paragraph\nhere.\n")
        #expect(blocks.map(\.text) == ["One line and its tail and more.", "Second paragraph here."])
    }

    @Test func aBoldSpanBrokenOverTwoLinesComesBackWhole() {
        #expect(BodyDisplay.blocks(in: "Some **bold\n  text** here.\n").map(\.text) == ["Some **bold text** here."])
    }

    @Test func listItemsStartBlocksAndTakeTheirContinuations() {
        let blocks = BodyDisplay.blocks(in: "Intro:\n- first\n  wrapped\n  - nested\n1. numbered\n  - [ ] todo\n  - [x] done\n  - [~] half\n")
        #expect(blocks == [
            BodyBlock(text: "Intro:"),
            BodyBlock(marker: "\u{2022}", text: "first wrapped"),
            BodyBlock(indent: 1, marker: "\u{2022}", text: "nested"),
            BodyBlock(marker: "1.", text: "numbered"),
            BodyBlock(indent: 1, marker: "\u{2610}", text: "todo"),
            BodyBlock(indent: 1, marker: "\u{2611}", text: "done"),
            BodyBlock(indent: 1, marker: "\u{25D0}", text: "half"),
        ])
    }

    @Test func tablesStayRowsAndRulesGo() {
        let blocks = BodyDisplay.blocks(in: "| a | b |\n|---|---|\n| 1 | 2 |\n\n---\n\n### Sub\ntext\n")
        #expect(blocks.map(\.style) == [.table, .table, .table, .heading, .paragraph])
        #expect(blocks[3].text == "Sub")
    }

    @Test func theLeadIsNotShownAgain() {
        #expect(shown("- [ ] **R5.5 Title here** (owner 2026-11-03).\n  Rest of it.\n").map(\.text) == ["(owner 2026-11-03). Rest of it."])
        #expect(shown("- [ ] **R5.5 Title here.** Rest.\n").map(\.text) == ["Rest."])
        #expect(shown("- [ ] **R5.5 Title\n  over two lines:** Rest.\n").map(\.text) == ["Rest."])
        #expect(shown("- [ ] S5.6 **Bold after the ID** [review]: words.\n").map(\.text) == ["[review]: words."])
        #expect(shown("- [ ] \u{23F8}\u{FE0F} **R6.10 A build** rest.\n").map(\.text) == ["rest."])
        #expect(shown("- [ ] **R7.5** \u{1F464} B4 framing review.\n").map(\.text) == ["B4 framing review."])
        #expect(shown("## R5 - Long context\n\nGoal: words.\n").map(\.text) == ["Goal: words."])
        // An import's lead opens with an ID of any project the plan has, not of three known ones
        #expect(shown("- [ ] **APP2.3 Title here.** Rest.\n").map(\.text) == ["Rest."])
    }

    @Test func aTextWrittenInBockaHasNoLeadToDrop() {
        #expect(shown("- [ ] R5.6 is the first of two steps\n", imported: false).map(\.text) == ["R5.6 is the first of two steps"])
    }

    @Test func aPlainLeadLosesItsIDAndKeepsItsSentence() {
        #expect(shown("- [ ] S5.4 The funding one-pager\n  with more (M).\n").map(\.text) == ["The funding one-pager with more (M)."])
    }

    @Test func anEditedBodyWithNoLeadIsShownAsIs() {
        #expect(shown("Plain text I wrote.\n").map(\.text) == ["Plain text I wrote."])
        #expect(shown("").isEmpty)
    }

    @Test func theLaneHidesItsOwnLetterOnly() {
        var item = Item(id: "R5.5", title: "t", kind: .category, project: "R", rank: 10)
        #expect(item.displayID(inLane: true) == "5.5")
        #expect(item.displayID(inLane: false) == "R5.5")
        item.project = "S"
        #expect(item.displayID(inLane: true) == "R5.5")
    }

    @Test func aClosedItemIsHiddenUnlessSomethingOpenIsUnderIt() throws {
        let text = "## R1 - One\n\n- [x] **R1.1 Done, open child**\n  - [ ] R1.1.1 Open.\n- [x] R1.2 Done alone.\n- [ ] R1.3 Open.\n"
        let store = store(of: try importing(text))
        #expect(store.outlineChildren(of: "R1", showClosed: false).map(\.id) == ["R1.1", "R1.3"])
        #expect(store.outlineChildren(of: "R1", showClosed: true).map(\.id) == ["R1.1", "R1.2", "R1.3"])
    }

    @Test func sidebarCountsFollowTheReadAcrossEdits() throws {
        var result = try importing("## R1 - One\n\n- [ ] R1.1 A.\n- [ ] R1.2 B.\n")
        let before = PlanLists(store(of: result))
        let index = try #require(result.items.firstIndex { $0.id == "R1.1" })
        result.items[index].reviewed = true
        result.items[index].status = .done
        let store = store(of: result)
        let after = PlanLists(store)
        #expect(before.totals(for: "R").open == after.totals(for: "R").open + 1)
        for project in ["R", "empty"] {
            let counts = after.totals(for: project)
            #expect(counts.open == store.openCount(project: project))
            #expect(counts.closed == store.closedCount(project: project))
            #expect(counts.done == store.doneCount(project: project))
            #expect(counts.reviewed == store.reviewedCount(project: project).reviewed)
            #expect(counts.total == store.reviewedCount(project: project).total)
        }
    }

    @Test func reviewedCountsPerProject() throws {
        var result = try importing("## R1 - One\n\n- [ ] R1.1 A.\n")
        result.items[result.items.firstIndex { $0.id == "R1.1" }!].reviewed = true
        let count = store(of: result).reviewedCount(project: "R")
        #expect(count.reviewed == 1)
        #expect(count.total == 2)
    }

    @Test func aDropMapsToTheMoveTheLayerAllows() throws {
        let store = store(of: try importing("## R1 - One\n\n- [ ] **R1.1 A**\n  - [ ] R1.1.1 Task.\n- [ ] R1.2 B.\n\n## R2 - Two\n\n- [ ] R2.1 C.\n"))
        func plan(_ a: String, _ b: String, _ zone: DropZone) -> DropPlan? {
            DropPlan.plan(store, dragged: a, target: b, zone: zone)
        }
        #expect(plan("R1.2", "R1.1", .before) == DropPlan(parent: "R1", position: .before("R1.1")))
        #expect(plan("R1.2", "R2.1", .after) == DropPlan(parent: "R2", position: .after("R2.1")))
        #expect(plan("R1.1.1", "R1.2", .into) == DropPlan(parent: "R1.2", position: .end))
        #expect(plan("R1.2", "R2", .into) == DropPlan(parent: "R2", position: .end))
        #expect(plan("R2", "R", .into) == DropPlan(parent: "R", position: .end))
        #expect(plan("R1.2", "R1.2", .into) == nil)
        #expect(plan("R1.1", "R2.1", .into) == nil)
        #expect(plan("R1.1", "R1.1.1", .before) == nil)
        #expect(plan("R1", "R2", .into) == nil)
        #expect(plan("R1", "R", .before) == nil)
    }

    @Test func theZoneComesFromTheHeight() {
        #expect(DropZone.at(y: 2, height: 30) == .before)
        #expect(DropZone.at(y: 15, height: 30) == .into)
        #expect(DropZone.at(y: 28, height: 30) == .after)
    }
}
