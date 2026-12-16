import Foundation
import Testing
@testable import BockaCore

private func item(_ id: String, _ kind: ItemKind, parent: String?, rank: Int, _ change: (inout Item) -> Void = { _ in }) -> Item {
    var made = Item(id: id, title: "t \(id)", kind: kind, project: "R", parent: parent, rank: rank, reviewed: true)
    change(&made)
    return made
}

private let store = Store(items: [
    item("R", .project, parent: nil, rank: 10),
    item("R1", .segment, parent: "R", rank: 10),
    item("R1.1", .category, parent: "R1", rank: 10) { $0.ownerDecision = "small?" },
    item("R1.2", .category, parent: "R1", rank: 20) { $0.ownerDecision = "big?" },
    item("R1.2.1", .assignment, parent: "R1.2", rank: 10),
    item("R1.2.2", .assignment, parent: "R1.2", rank: 20) { $0.status = .done },
    item("R2", .segment, parent: "R", rank: 20),
    item("R2.1", .category, parent: "R2", rank: 10) { $0.ownerAction = "sign" },
    item("R2.2", .category, parent: "R2", rank: 20) { $0.blockedBy = ["R2.1"] },
    item("R2.3", .category, parent: "R2", rank: 30) { $0.blockedBy = ["R2.2"] },
    item("R2.4", .category, parent: "R2", rank: 40) { $0.blockedBy = ["R2.1"] },
    item("R3", .segment, parent: "R", rank: 30),
    item("R3.1", .category, parent: "R3", rank: 10) { $0.ownerDecision = "lone?" },
])

@Suite struct UnblocksTests {
    @Test func theSubtreeCountsOpenItemsOnly() {
        #expect(store.unblocks("R1.2").map(\.id) == ["R1.2.1"])
    }

    @Test func blockedByCountsThroughAChain() {
        #expect(Set(store.unblocks("R2.1").map(\.id)) == ["R2.2", "R2.3", "R2.4"])
    }

    @Test func nothingWaitingIsZero() {
        #expect(store.unblocks("R3.1").isEmpty)
    }

    @Test func aLoopEnds() {
        let loop = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) { $0.blockedBy = ["R2"] },
            item("R2", .segment, parent: "R", rank: 20) { $0.blockedBy = ["R1"] },
        ])
        #expect(loop.unblocks("R1").map(\.id) == ["R2"])
    }
}

@Suite struct DecisionQueueTests {
    @Test func groupsGoByWhatTheyUnblockThenThePlan() {
        #expect(store.decisionQueue().map(\.id) == ["R2", "R1", "R3"])
        #expect(store.decisionQueue().map(\.unblocks) == [3, 1, 0])
    }

    @Test func requestsInAGroupGoByWhatTheyUnblock() {
        let group = store.decisionQueue().first { $0.id == "R1" }
        #expect(group?.entries.map(\.request.item.id) == ["R1.2", "R1.1"])
    }

    @Test func aSegmentAskingItselfIsItsOwnGroup() {
        let plan = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) { $0.ownerDecision = "which?" },
        ])
        #expect(plan.decisionQueue().map(\.id) == ["R1"])
    }

    @Test func everyRequestIsInTheQueueOnce() {
        #expect(store.decisionQueue().flatMap(\.entries).count == store.ownerRequests().count)
    }
}

private func scratch() throws -> (URL, Mutator) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-dq-\(UUID().uuidString)")
    try StoreFolder.create(at: dir, name: "t")
    var mutator = try testMutator(dir: dir, actor: "owner", today: { "2026-11-05" })
    try mutator.createProject("T", title: "Test")
    try mutator.create(parent: "T", title: "Seg")
    try mutator.create(parent: "T1", title: "Cat")
    return (dir, mutator)
}

private let pair = [OwnerOption("Keep it, as it is", why: "it costs nothing"), OwnerOption("Drop it")]

@Suite struct PicklistRuleTests {
    @Test func aQuestionAloneIsRefused() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        do {
            try mutator.setOwnerDecision("T1.1", "Which?")
            Issue.record("not refused")
        } catch {
            #expect("\(error)".contains("two to four options"))
            #expect("\(error)".contains("owner_options="))
        }
        #expect(mutator.store.item("T1.1")?.ownerDecision == nil)
    }

    @Test(arguments: [1, 5])
    func theCountMustBeTwoToFour(count: Int) throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        let options = (1...count).map { OwnerOption("Answer \($0)") }
        #expect(throws: MutationError.self) { try mutator.setOwnerDecision("T1.1", "Which?", options: options) }
    }

    @Test func changingAQuestionNeedsItsOptionsAgain() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        #expect(throws: MutationError.self) { try mutator.setOwnerDecision("T1.1", "Which, now?") }
        #expect(mutator.store.item("T1.1")?.ownerDecision == "Which?")
    }

    @Test func optionsCannotBeTakenAwayFromAQuestion() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        #expect(throws: MutationError.self) { try mutator.setOwnerOptions("T1.1", []) }
    }

    @Test func aBareOwnerMarkerCannotBeAdded() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.edit("T1.1", ItemEdit(markers: ["owner"])) }
    }

    @Test func anOwnerMarkerAlreadyThereCanStayAndGo() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        let path = dir.appendingPathComponent("items/T/T1.1.md")
        let text = try String(contentsOf: path, encoding: .utf8).replacingOccurrences(of: "status: open\n", with: "status: open\nmarkers: [owner]\n")
        try text.write(to: path, atomically: true, encoding: .utf8)
        try mutator.reload()
        try mutator.edit("T1.1", ItemEdit(markers: ["owner", "hold"]))
        try mutator.edit("T1.1", ItemEdit(markers: []))
        #expect(mutator.store.item("T1.1")?.markers == [])
    }

    @Test func aNewItemAndAnImportCarryNoQuestion() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        let made = try mutator.create(parent: "T1", title: "Fresh")
        #expect(mutator.store.item(made.createdID ?? "")?.ownerDecision == nil)
        let imported = try importing("## R1 - One\n\n- [ ] **R1.1** A thing \u{1F464}\n")
        #expect(imported.items.allSatisfy { $0.ownerDecision == nil })
    }

    @Test func aQuestionWithoutOptionsStillLoadsAndCheckWarnsOnce() {
        let old = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) { $0.ownerDecision = "q" },
            item("R2", .segment, parent: "R", rank: 20) {
                $0.ownerDecision = "done with"
                $0.status = .done
            },
        ])
        #expect(old.check().warnings == ["R1: owner_decision has no options yet"])
        #expect(old.check().errors.isEmpty)
        #expect(old.item("R1")?.lacksOptions == true)
    }

    @Test func checkWarnsAboutOptionsThatMeanNothing() {
        let lone = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) { $0.ownerOptions = pair },
            item("R2", .segment, parent: "R", rank: 20) {
                $0.ownerDecision = "q"
                $0.ownerOptions = [OwnerOption("A")]
            },
            item("R3", .segment, parent: "R", rank: 30) { $0.ownerDiscuss = "2026-11-05" },
        ])
        let warnings = lone.check().warnings
        #expect(warnings.contains("R1: owner_options with no owner_decision"))
        #expect(warnings.contains("R2: owner_options has 1, not two to four"))
        #expect(warnings.contains("R3: owner_discuss with no owner_decision"))
    }
}

@Suite struct AnswerOptionTests {
    @Test func theLineRoundTrips() {
        let line = "Keep it, as it is :: it costs nothing | Drop it"
        #expect(OwnerOptions.parse(line) == pair)
        #expect(OwnerOptions.render(pair) == line)
    }

    @Test func optionsRoundTripThroughAFile() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which, then?", options: pair)
        #expect(try Store.load(dir).item("T1.1")?.ownerOptions == pair)
    }

    @Test func theFirstIsRecommendedAndOnlyTheFirst() {
        let made = item("R1", .segment, parent: "R", rank: 10) { $0.ownerOptions = pair }
        #expect(made.picklist.map(\.recommended) == [true, false])
        #expect(made.picklist.first?.why == "it costs nothing")
    }

    @Test func theFirstUseRaisesTheFormat() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.baseFormat)
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.picklistFormat)
    }

    @Test func aRefusedQuestionLeavesTheFormatAlone() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.setOwnerDecision("T1.1", "Which?") }
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.baseFormat)
    }

    @Test func aBuildThatStopsAtFormatThreeRefusesWithAPlainMessage() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        #expect(throws: StoreError.self) { try StoreFolder.readMarker(dir, knownFormat: 3) }
    }

    @Test(arguments: [(["A", "A"], "twice"), (["A | B", "C"], "|"), (["A :: B", "C"], "::"), (["A", " "], "empty")])
    func badOptionsAreRefused(labels: [String], word: String) throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        do {
            try mutator.setOwnerDecision("T1.1", "Which?", options: labels.map { OwnerOption($0) })
            Issue.record("not refused")
        } catch {
            #expect("\(error)".contains(word))
        }
    }

    @Test func optionsNeedAQuestion() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.setOwnerOptions("T1.1", pair) }
    }

    @Test func clearingTheQuestionClearsTheRest() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.discuss("T1.1", comment: nil)
        try mutator.setOwnerDecision("T1.1", nil)
        let item = mutator.store.item("T1.1")
        #expect(item?.ownerOptions == [])
        #expect(item?.ownerDiscuss == nil)
    }

    @Test func anAnswerClosesTheQuestionAndGoesInTheBody() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.edit("T1.1", ItemEdit(body: "The text.\n"))
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.discuss("T1.1", comment: "hm")
        try mutator.answerDecision("T1.1", "Drop it")
        let item = mutator.store.item("T1.1")
        #expect(item?.ownerDecision == nil)
        #expect(item?.ownerOptions == [])
        #expect(item?.ownerDiscuss == nil)
        #expect(item?.body == "The text.\n\nOwner's answer, 2026-11-05: Drop it (asked: Which?)\n")
        #expect(mutator.store.readiness(of: "T1.1")?.isReady == true)
    }

    @Test func anAnswerOnAnEmptyBodyStartsIt() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.answerDecision("T1.1", "Free words")
        #expect(mutator.store.item("T1.1")?.body == "Owner's answer, 2026-11-05: Free words (asked: Which?)\n")
    }

    @Test func noQuestionNothingToAnswer() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.answerDecision("T1.1", "A") }
    }
}

@Suite struct DiscussTests {
    @Test func itKeepsTheQuestionAndRecordsTheDayAndComment() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.discuss("T1.1", comment: " neither: see me ")
        let item = mutator.store.item("T1.1")
        #expect(item?.ownerDecision == "Which?")
        #expect(item?.ownerOptions == pair)
        #expect(item?.ownerDiscuss == "2026-11-05: neither: see me")
        #expect(item?.discussion?.date == "2026-11-05")
        #expect(item?.discussion?.comment == "neither: see me")
        #expect(try Store.load(dir).item("T1.1")?.ownerDiscuss == "2026-11-05: neither: see me")
    }

    @Test(arguments: [nil, "", "  "] as [String?])
    func theCommentIsOptional(comment: String?) throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.discuss("T1.1", comment: comment)
        #expect(mutator.store.item("T1.1")?.ownerDiscuss == "2026-11-05")
        #expect(mutator.store.item("T1.1")?.discussion?.comment == nil)
    }

    @Test func aQuestionFiledBeforeTheRuleCanBeDiscussed() {
        let plan = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) {
                $0.ownerDecision = "q"
                $0.ownerDiscuss = "2026-11-05"
            },
        ])
        #expect(plan.decisionQueue().map(\.id) == [DecisionQueue.discussID])
    }

    @Test func newOptionsOrANewQuestionClearIt() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.setOwnerDecision("T1.1", "Which?", options: pair)
        try mutator.discuss("T1.1", comment: nil)
        try mutator.setOwnerOptions("T1.1", [OwnerOption("X"), OwnerOption("Y")])
        #expect(mutator.store.item("T1.1")?.ownerDiscuss == nil)
        try mutator.discuss("T1.1", comment: nil)
        try mutator.setOwnerDecision("T1.1", "Which, now?", options: pair)
        #expect(mutator.store.item("T1.1")?.ownerDiscuss == nil)
    }

    @Test func noQuestionNothingToDiscuss() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.discuss("T1.1", comment: nil) }
    }

    @Test func itMovesToAGroupAtTheEnd() {
        let plan = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) {
                $0.ownerDecision = "q"
                $0.ownerDiscuss = "2026-11-05"
            },
            item("R1.1", .category, parent: "R1", rank: 10),
            item("R2", .segment, parent: "R", rank: 20) { $0.ownerDecision = "p" },
        ])
        let queue = plan.decisionQueue()
        #expect(queue.map(\.id) == ["R2", DecisionQueue.discussID])
        #expect(queue.last?.title == "You asked to discuss")
        #expect(queue.last?.entries.map(\.request.item.id) == ["R1"])
    }
}

/// An owner action is something only the owner can do. The owner says it is done, or says what went wrong.
@Suite struct OwnerActionTests {
    private func withAction() throws -> (URL, Mutator) {
        let (dir, start) = try scratch()
        var mutator = start
        try mutator.setStatus("T1.1", .partial, note: "the owner's look is left")
        try mutator.setOwnerAction("T1.1", "Look at the header text")
        return (dir, mutator)
    }

    @Test func doneClosesTheItemAndSaysSoInTheBody() throws {
        let (dir, start) = try withAction()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.confirmAction("T1.1")
        let item = try #require(mutator.store.item("T1.1"))
        #expect(item.status == .done)
        #expect(item.closed == "2026-11-05")
        #expect(item.ownerAction == nil)
        #expect(item.body.hasSuffix("Owner confirmed, 2026-11-05: Look at the header text\n"))
        #expect(mutator.store.ownerRequests(project: nil).isEmpty)
        #expect(try Store.load(dir).item("T1.1")?.status == .done)
    }

    @Test func doneNeedsAnActionAndNoOpenWorkBelow() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.confirmAction("T1.1") }
        try mutator.setOwnerAction("T1.1", "Look")
        try mutator.create(parent: "T1.1", title: "Still to do")
        #expect(throws: MutationError.self) { try mutator.confirmAction("T1.1") }
        #expect(mutator.store.item("T1.1")?.ownerAction == "Look")
    }

    @Test func aProblemHandsTheItemBackWithTheComment() throws {
        let (dir, start) = try withAction()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.reportProblem("T1.1", comment: " the keys went nowhere after closing a pane ")
        let item = try #require(mutator.store.item("T1.1"))
        #expect(item.status == .partial)
        #expect(item.ownerAction == nil)
        #expect(item.ownerProblem == "2026-11-05: the keys went nowhere after closing a pane")
        #expect(item.problem?.date == "2026-11-05")
        #expect(item.problem?.comment == "the keys went nowhere after closing a pane")
        #expect(item.body.hasSuffix("Owner reported a problem, 2026-11-05: the keys went nowhere after closing a pane (the step was: Look at the header text)\n"))
        #expect(mutator.store.ownerRequests(project: nil).isEmpty)
        #expect(mutator.store.readiness(of: "T1.1")?.state == .ready)
        #expect(mutator.store.ownerProblems(project: nil).map(\.id) == ["T1.1"])
        #expect(try Store.load(dir).item("T1.1")?.ownerProblem == "2026-11-05: the keys went nowhere after closing a pane")
    }

    @Test(arguments: [nil, "", "   "] as [String?])
    func aProblemNeedsItsComment(comment: String?) throws {
        let (dir, start) = try withAction()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.reportProblem("T1.1", comment: comment) }
        #expect(mutator.store.item("T1.1")?.ownerAction == "Look at the header text")
        #expect(mutator.store.item("T1.1")?.ownerProblem == nil)
    }

    @Test func noActionNothingToReport() throws {
        let (dir, start) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        #expect(throws: MutationError.self) { try mutator.reportProblem("T1.1", comment: "x") }
    }

    @Test func aNewActionOrClosingClearsTheProblem() throws {
        let (dir, start) = try withAction()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.reportProblem("T1.1", comment: "x")
        try mutator.setOwnerAction("T1.1", "Look again")
        #expect(mutator.store.item("T1.1")?.ownerProblem == nil)
        try mutator.reportProblem("T1.1", comment: "y")
        try mutator.setStatus("T1.1", .done)
        #expect(mutator.store.item("T1.1")?.ownerProblem == nil)
        try mutator.setStatus("T1.1", .open)
        try mutator.setOwnerAction("T1.1", "Third look")
        try mutator.reportProblem("T1.1", comment: "z")
        try mutator.clearOwnerProblem("T1.1")
        #expect(mutator.store.item("T1.1")?.ownerProblem == nil)
    }

    @Test func theFirstProblemRaisesTheFormatAndAnOlderBuildRefuses() throws {
        let (dir, start) = try withAction()
        defer { try? FileManager.default.removeItem(at: dir) }
        var mutator = start
        try mutator.confirmAction("T1.1")
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.baseFormat)
        try mutator.setStatus("T1.1", .open)
        try mutator.setOwnerAction("T1.1", "Look")
        try mutator.reportProblem("T1.1", comment: "x")
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.problemFormat)
        #expect(throws: StoreError.self) { try StoreFolder.readMarker(dir, knownFormat: 4) }
    }

    @Test func checkWarnsAboutAProblemOnAClosedItem() throws {
        let plan = Store(items: [
            item("R", .project, parent: nil, rank: 10),
            item("R1", .segment, parent: "R", rank: 10) { $0.ownerProblem = "2026-11-05: x"; $0.status = .done },
        ])
        #expect(plan.check().warnings.contains("R1: owner_problem on a closed item"))
    }
}
