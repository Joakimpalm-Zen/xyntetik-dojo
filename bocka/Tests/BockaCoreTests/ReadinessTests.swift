import Testing
@testable import BockaCore

/// R > R1 > R1.1 > R1.1.1 and R1.1.2, R1.2, with the fields each test sets on top.
private func plan(_ change: (inout [String: Item]) -> Void = { _ in }, retired: [String: [String]] = [:]) -> Store {
    func make(_ id: String, _ kind: ItemKind, parent: String?, rank: Int) -> Item {
        Item(id: id, title: "t \(id)", kind: kind, project: "R", parent: parent, rank: rank, reviewed: true)
    }
    var items = [
        "R": make("R", .project, parent: nil, rank: 10),
        "R1": make("R1", .segment, parent: "R", rank: 10),
        "R1.1": make("R1.1", .category, parent: "R1", rank: 10),
        "R1.1.1": make("R1.1.1", .assignment, parent: "R1.1", rank: 10),
        "R1.1.2": make("R1.1.2", .assignment, parent: "R1.1", rank: 20),
        "R1.2": make("R1.2", .category, parent: "R1", rank: 20),
    ]
    change(&items)
    return Store(items: Array(items.values), retired: RetiredIDs(files: retired))
}

private func state(_ store: Store, _ id: String) -> Readiness.State? { store.readiness(of: id)?.state }

@Suite struct ReadinessStateTests {
    @Test func aFreeLeafIsReady() {
        let store = plan()
        #expect(state(store, "R1.1.1") == .ready)
        #expect(state(store, "R1.2") == .ready)
    }

    @Test(arguments: [ItemStatus.done, .declined, .deferred, .killed])
    func anyClosedStatusIsClosed(status: ItemStatus) {
        let store = plan { $0["R1.2"]?.status = status }
        #expect(state(store, "R1.2") == .closed)
    }

    @Test func aPartialItemIsStillToPickUp() {
        let store = plan { $0["R1.2"]?.status = .partial }
        #expect(state(store, "R1.2") == .ready)
    }

    @Test(arguments: [ItemStatus.declined, .deferred, .killed])
    func aClosedAncestorHidesWhatIsUnderIt(status: ItemStatus) {
        let store = plan { $0["R1.1"]?.status = status }
        let found = store.readiness(of: "R1.1.2")
        #expect(found?.state == .underClosed)
        #expect(found?.source == "R1.1")
        #expect(found?.reason == "under R1.1, which is \(status.rawValue)")
    }

    @Test func aClosedAncestorHidesAtAnyDepth() {
        let store = plan { $0["R1"]?.status = .killed }
        #expect(store.readiness(of: "R1.1.1")?.source == "R1")
    }

    @Test func aDoneAncestorDoesNotHideAnOpenChildAndCheckWarns() {
        let store = plan { $0["R1.1"]?.status = .done }
        #expect(state(store, "R1.1.2") == .ready)
        #expect(store.check().warnings.contains("R1.1.2: open under R1.1, which is done"))
    }

    @Test func aDoneItemWithDoneChildrenDrawsNoWarning() {
        let store = plan {
            $0["R1.1"]?.status = .done
            $0["R1.1.1"]?.status = .done
            $0["R1.1.2"]?.status = .killed
        }
        #expect(!store.check().warnings.contains { $0.contains("which is done") })
    }

    @Test func anItemWithOpenWorkBelowIsAContainer() {
        let store = plan()
        #expect(state(store, "R1.1") == .container)
        #expect(store.readiness(of: "R1.1")?.source == "R1.1.1")
    }

    @Test func aPartialChildCountsAsOpenWork() {
        let store = plan {
            $0["R1.1.1"]?.status = .done
            $0["R1.1.2"]?.status = .partial
        }
        #expect(state(store, "R1.1") == .container)
    }

    @Test func anItemWhoseChildrenAreClosedComesForward() {
        let store = plan {
            $0["R1.1.1"]?.status = .done
            $0["R1.1.2"]?.status = .deferred
        }
        #expect(state(store, "R1.1") == .ready)
    }

    /// R with one segment and nothing under it.
    private func emptySegment(_ change: (inout [String: Item]) -> Void = { _ in }, retired: [String: [String]] = [:]) -> Store {
        plan({
            $0["R1.1.1"] = nil
            $0["R1.1.2"] = nil
            $0["R1.2"] = nil
            $0["R1.1"] = nil
            change(&$0)
        }, retired: retired)
    }

    @Test func aProjectIsNeverListedEvenEmpty() {
        let store = plan { $0 = ["R": $0["R"]!] }
        #expect(state(store, "R") == .container)
        #expect(store.readyList().count == 0)
    }

    @Test func aSegmentWithNoChildrenIsALeaf() {
        let store = emptySegment()
        #expect(state(store, "R1") == .ready)
        #expect(store.readyList().reviewed.map(\.id) == ["R1"])
    }

    @Test func anEmptySegmentWaitsLikeAnyLeaf() {
        #expect(state(emptySegment { $0["R1"]?.hold = "not now" }, "R1") == .held)
        #expect(state(emptySegment { $0["R1"]?.ownerDecision = "which?" }, "R1") == .needsOwner)
        let today = "2026-11-05"
        let claimed = emptySegment {
            $0["R1"]?.claimedBy = "agent"
            $0["R1"]?.claimed = today
        }
        #expect(state(claimed, "R1") == .inProgress)
        #expect(claimed.check(today: today).warnings.isEmpty)
    }

    @Test func aSegmentWithOnlyClosedChildrenStaysAHeader() {
        let store = plan {
            $0["R1.1.1"]?.status = .done
            $0["R1.1.2"]?.status = .done
            $0["R1.1"]?.status = .done
            $0["R1.2"]?.status = .killed
        }
        let found = store.readiness(of: "R1")
        #expect(found?.state == .container)
        #expect(found?.reason == "a segment with items under it is not picked up itself")
        #expect(store.readyList().count == 0)
    }

    @Test func aSegmentWhoseChildrenWereRetiredStaysAHeader() {
        let store = emptySegment(retired: ["R1.4": ["old.md"]])
        #expect(state(store, "R1") == .container)
        #expect(store.readyList().count == 0)
    }

    @Test func aRetiredNumberOfAnotherSegmentDoesNotCount() {
        #expect(state(emptySegment(retired: ["R12.4": ["old.md"], "R1": ["old.md"]]), "R1") == .ready)
    }

    @Test func aHoldCoversTheWholeSubtree() {
        let store = plan { $0["R1"]?.hold = "not now" }
        for id in ["R1.1.1", "R1.1.2", "R1.2"] {
            #expect(state(store, id) == .held)
            #expect(store.readiness(of: id)?.source == "R1")
        }
        #expect(store.readiness(of: "R1.2")?.reason == "held by R1: not now")
    }

    @Test func aHoldOnTheProjectCoversItToo() {
        let store = plan { $0["R"]?.hold = "all of it" }
        #expect(store.readiness(of: "R1.2")?.source == "R")
    }

    @Test func theNearestHolderGivesTheReason() {
        let store = plan {
            $0["R1"]?.hold = "far"
            $0["R1.1"]?.hold = "near"
        }
        #expect(store.readiness(of: "R1.1.1")?.reason == "held by R1.1: near")
        #expect(store.readiness(of: "R1.2")?.reason == "held by R1: far")
    }

    @Test func anItemsOwnHoldBeatsAnAncestors() {
        let store = plan {
            $0["R1"]?.hold = "far"
            $0["R1.2"]?.hold = "mine"
        }
        #expect(store.readiness(of: "R1.2")?.reason == "held: mine")
    }

    @Test(arguments: [ItemStatus.open, .partial, .deferred])
    func aTargetBlocksWhileOpenPartialOrDeferred(status: ItemStatus) {
        let store = plan {
            $0["R1.2"]?.status = status
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        let found = store.readiness(of: "R1.1.1")
        #expect(found?.state == .blocked)
        #expect(found?.target == "R1.2")
        #expect(found?.reason == "blocked by R1.2, which is \(status.rawValue)")
    }

    @Test(arguments: [ItemStatus.done, .declined, .killed])
    func aTargetStopsBlockingWhenClosed(status: ItemStatus) {
        let store = plan {
            $0["R1.2"]?.status = status
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        #expect(state(store, "R1.1.1") == .ready)
    }

    @Test func aRetiredTargetDoesNotBlock() {
        let store = plan({ $0["R1.2"]?.blockedBy = ["R9.9"] }, retired: ["R9.9": ["a.md"]])
        #expect(state(store, "R1.2") == .ready)
    }

    @Test func aBlockOnAnAncestorIsInherited() {
        let store = plan { $0["R1.1"]?.blockedBy = ["R1.2"] }
        let found = store.readiness(of: "R1.1.2")
        #expect(found?.state == .blocked)
        #expect(found?.source == "R1.1")
        #expect(found?.reason == "R1.1 is blocked by R1.2, which is open")
    }

    @Test func anItemDoesNotWaitOnSomethingThatContainsIt() {
        let store = plan { $0["R1"]?.blockedBy = ["R1.1"] }
        #expect(state(store, "R1.1.1") == .ready)
        #expect(state(store, "R1.2") == .blocked)
    }

    @Test func anOwnerDecisionOrActionNeedsTheOwnerAndIsInherited() {
        let decision = plan { $0["R1.1"]?.ownerDecision = "Which box?" }
        #expect(state(decision, "R1.1.2") == .needsOwner)
        #expect(decision.readiness(of: "R1.1.2")?.reason == "needs the owner via R1.1: Which box?")
        let action = plan { $0["R1.2"]?.ownerAction = "Sign it" }
        #expect(state(action, "R1.2") == .needsOwner)
        #expect(action.readiness(of: "R1.2")?.reason == "needs the owner: Sign it")
    }

    @Test func theOrderIsClosedThenContainerThenHeldThenBlockedThenOwner() {
        var store = plan {
            $0["R1.2"]?.status = .done
            $0["R1.2"]?.hold = "x"
        }
        #expect(state(store, "R1.2") == .closed)
        store = plan {
            $0["R1"]?.status = .killed
            $0["R1.2"]?.hold = "x"
        }
        #expect(state(store, "R1.2") == .underClosed)
        store = plan { $0["R1.1"]?.hold = "x" }
        #expect(state(store, "R1.1") == .container)
        store = plan {
            $0["R1.1.1"]?.hold = "x"
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
            $0["R1.1.1"]?.ownerAction = "y"
        }
        #expect(state(store, "R1.1.1") == .held)
        store = plan {
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
            $0["R1.1.1"]?.ownerAction = "y"
        }
        #expect(state(store, "R1.1.1") == .blocked)
    }

    @Test func anAncestorsHoldOutranksAnItemsOwnBlock() {
        let store = plan {
            $0["R1"]?.hold = "x"
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        #expect(state(store, "R1.1.1") == .held)
    }
}

@Suite struct ReadinessMarkerTests {
    @Test(arguments: [("hold", Readiness.State.held), ("blocked", .blocked), ("owner", .needsOwner)])
    func aMarkerCountsWhetherOrNotTheItemIsReviewed(marker: String, expected: Readiness.State) {
        for reviewed in [false, true] {
            let store = plan {
                $0["R1.2"]?.reviewed = reviewed
                $0["R1.2"]?.markers = [marker]
            }
            let found = store.readiness(of: "R1.2")
            #expect(found?.state == expected)
            #expect(found?.fromMarker == true)
            #expect(found?.reason.hasSuffix(": marked in the plan") == true)
        }
    }

    @Test(arguments: [("hold", Readiness.State.held), ("blocked", .blocked), ("owner", .needsOwner)])
    func aMarkerIsInheritedLikeTheField(marker: String, expected: Readiness.State) {
        let store = plan {
            $0["R1.1"]?.reviewed = false
            $0["R1.1"]?.markers = [marker]
        }
        let found = store.readiness(of: "R1.1.2")
        #expect(found?.state == expected)
        #expect(found?.source == "R1.1")
    }

    @Test func aClearedMarkerCountsForNothing() {
        let store = plan {
            $0["R1.2"]?.reviewed = false
            $0["R1.2"]?.markers = []
        }
        #expect(state(store, "R1.2") == .ready)
        #expect(store.ownerRequests().isEmpty)
    }

    @Test func aChildInheritsAMarkerWhateverIsReviewed() {
        for reviewed in [false, true] {
            let store = plan {
                $0["R1.1"]?.reviewed = reviewed
                $0["R1.1"]?.markers = ["hold"]
            }
            #expect(state(store, "R1.1.1") == .held)
        }
    }

    @Test func aTypedHoldGivesItsReasonBeforeAMarkerOnTheSameItem() {
        let store = plan {
            $0["R1.2"]?.reviewed = false
            $0["R1.2"]?.markers = ["hold"]
            $0["R1.2"]?.hold = "typed"
        }
        #expect(store.readiness(of: "R1.2")?.reason == "held: typed")
        #expect(store.readiness(of: "R1.2")?.fromMarker == false)
    }

    @Test func aNearerMarkerGivesTheReasonOverAFartherField() {
        let store = plan {
            $0["R1"]?.hold = "far"
            $0["R1.2"]?.reviewed = false
            $0["R1.2"]?.markers = ["hold"]
        }
        #expect(store.readiness(of: "R1.2")?.source == "R1.2")
    }
}

@Suite struct ReadyListTests {
    @Test func theListFollowsThePlanAcrossProjects() {
        let store = plan {
            $0["A"] = Item(id: "A", title: "a", kind: .project, project: "A", rank: 5, reviewed: true)
            $0["A1"] = Item(id: "A1", title: "a1", kind: .segment, project: "A", parent: "A", rank: 10, reviewed: true)
            $0["A1.1"] = Item(id: "A1.1", title: "a11", kind: .category, project: "A", parent: "A1", rank: 10, reviewed: true)
            // Rank, not the ID, is the order.
            $0["R1.1.1"]?.rank = 30
        }
        #expect(store.readyList().reviewed.map(\.id) == ["A1.1", "R1.1.2", "R1.1.1", "R1.2"])
    }

    @Test func theUnreviewedAreApartWithTheirOpenMentions() {
        let store = plan({
            $0["R1.2"]?.reviewed = false
            $0["R1.2"]?.mentions = ["R1.1.1", "R1.1.2", "R9.9", "R8.8"]
            $0["R1.1.2"]?.status = .done
        }, retired: ["R9.9": ["a.md"]])
        let list = store.readyList()
        #expect(list.reviewed.map(\.id) == ["R1.1.1"])
        #expect(list.notReviewed.map(\.id) == ["R1.2"])
        #expect(list.notReviewed.first?.openMentions == ["R1.1.1"])
    }

    @Test func aHeldItemIsNotListed() {
        let store = plan { $0["R1.1"]?.hold = "x" }
        #expect(store.readyList().reviewed.map(\.id) == ["R1.2"])
    }

    @Test func anItemsOwnFamilyIsLeftOutOfItsOpenMentions() {
        let store = plan {
            $0["R1.1.1"]?.mentions = ["R1.1", "R1", "R", "R1.2", "R1.1.1"]
            $0["R1.1.1"]?.reviewed = false
            $0["R1.2"]?.mentions = ["R1.1"]
            $0["R1.2"]?.reviewed = false
        }
        let list = store.readyList()
        #expect(list.notReviewed.first { $0.id == "R1.1.1" }?.openMentions == ["R1.2"])
        // A cousin's parent is not family.
        #expect(list.notReviewed.first { $0.id == "R1.2" }?.openMentions == ["R1.1"])
    }

    @Test func aDescendantIsLeftOutOfOpenMentionsToo() {
        let store = plan {
            $0["R1.1.1"]?.status = .done
            $0["R1.1.2"]?.status = .done
            $0["R1.1.3"] = Item(id: "R1.1.3", title: "t", kind: .assignment, project: "R", parent: "R1.1", rank: 30, status: .deferred)
            $0["R1.1"]?.mentions = ["R1.1.3", "R1.2"]
        }
        #expect(store.openMentions(of: store.item("R1.1")!) == ["R1.2"])
        let open = plan { $0["R1.1"]?.mentions = ["R1.1.2", "R1.2"] }
        #expect(open.openMentions(of: open.item("R1.1")!) == ["R1.2"])
    }

    @Test func theListFiltersByProject() {
        let store = plan {
            $0["A"] = Item(id: "A", title: "a", kind: .project, project: "A", rank: 5, reviewed: true)
        }
        #expect(store.readyList(project: "A").count == 0)
        #expect(store.readyList(project: "R").count == 3)
    }

    @Test func runsOnKeepsTheEmptyAndTheNamed() {
        let store = plan {
            $0["R1.1.1"]?.runsOn = ["lab"]
            $0["R1.1.2"]?.runsOn = ["mac", "lab"]
            $0["R1.2"]?.runsOn = []
        }
        #expect(store.readyList(runsOn: "mac").reviewed.map(\.id) == ["R1.1.2", "R1.2"])
    }
}

@Suite struct OwnerRequestTests {
    @Test func aRequestIsListedOnceOnTheItemThatAsks() {
        let store = plan { $0["R1.1"]?.ownerDecision = "Which box?" }
        let requests = store.ownerRequests()
        #expect(requests.map(\.item.id) == ["R1.1"])
        #expect(requests.first?.kind == .decision)
        #expect(requests.first?.text == "Which box?")
    }

    @Test func aMarkerIsARequestUntilCleared() {
        let store = plan { $0["R1.1"]?.markers = ["owner"] }
        #expect(store.item("R1.1")?.reviewed == true)
        #expect(store.ownerRequests().map(\.kind) == [.marker])
    }

    @Test func aMarkerAddsNothingBesideATypedField() {
        let store = plan {
            $0["R1.2"]?.reviewed = false
            $0["R1.2"]?.markers = ["owner"]
            $0["R1.2"]?.ownerAction = "Sign it"
        }
        #expect(store.ownerRequests().map(\.kind) == [.action])
    }

    @Test func bothFieldsAreListedInPlanOrder() {
        let store = plan {
            $0["R1.2"]?.ownerAction = "Sign it"
            $0["R1.2"]?.ownerDecision = "Which?"
            $0["R1.1.1"]?.ownerAction = "First"
        }
        #expect(store.ownerRequests().map(\.id) == ["R1.1.1/action", "R1.2/decision", "R1.2/action"])
    }

    @Test func closedWorkAsksNothing() {
        let store = plan {
            $0["R1.2"]?.ownerAction = "Sign it"
            $0["R1.2"]?.status = .done
            $0["R1.1"]?.status = .killed
            $0["R1.1.1"]?.ownerAction = "Under killed"
        }
        #expect(store.ownerRequests().isEmpty)
    }

    @Test func aHeldRequestStaysListedAndSaysSo() {
        let store = plan {
            $0["R1"]?.hold = "not now"
            $0["R1.2"]?.ownerAction = "Sign it"
        }
        #expect(store.ownerRequests().first?.alsoWaiting?.state == .held)
    }
}

@Suite struct BadgeTests {
    @Test func aContainerStillShowsWhatHoldsIt() {
        let store = plan { $0["R1.1"]?.hold = "x" }
        let item = store.item("R1.1")!
        #expect(store.readiness(of: item).state == .container)
        #expect(store.waitingCause(of: item)?.badge(on: "R1.1") == "held")
    }

    @Test func anInheritedBadgeSaysFromWhere() {
        let store = plan { $0["R1.1"]?.hold = "x" }
        let cause = store.waitingCause(of: store.item("R1.1.1")!)
        #expect(cause?.badge(on: "R1.1.1") == "held by R1.1")
        #expect(cause?.badge(on: "R1.1.1") { String($0.dropFirst()) } == "held by 1.1")
    }

    @Test func eachKindHasItsWord() {
        let blocked = plan { $0["R1.1"]?.blockedBy = ["R1.2"] }
        #expect(blocked.waitingCause(of: blocked.item("R1.1")!)?.badge(on: "R1.1") == "blocked")
        #expect(blocked.waitingCause(of: blocked.item("R1.1.2")!)?.badge(on: "R1.1.2") == "blocked via R1.1")
        let owner = plan { $0["R1.1"]?.ownerAction = "y" }
        #expect(owner.waitingCause(of: owner.item("R1.1")!)?.badge(on: "R1.1") == "owner")
        #expect(owner.waitingCause(of: owner.item("R1.1.2")!)?.badge(on: "R1.1.2") == "owner via R1.1")
    }

    @Test func closedAndFreeItemsHaveNoBadge() {
        let store = plan {
            $0["R1.2"]?.status = .done
            $0["R1.2"]?.hold = "x"
        }
        #expect(store.waitingCause(of: store.item("R1.2")!) == nil)
        #expect(store.waitingCause(of: store.item("R1.1.1")!) == nil)
    }
}

@Suite struct ReadinessCheckTests {
    @Test(arguments: [ItemStatus.declined, .killed])
    func aLinkToAClosedTargetIsStale(status: ItemStatus) {
        let store = plan {
            $0["R1.2"]?.status = status
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        #expect(store.check().warnings.contains("R1.1.1: blocked_by R1.2, which is \(status.rawValue). The link is stale."))
    }

    @Test func aLinkToAnAncestorOrDescendantMeansNothing() {
        let store = plan {
            $0["R1.1.1"]?.blockedBy = ["R1"]
            $0["R1.1"]?.blockedBy = ["R1.1.2"]
        }
        let warnings = store.check().warnings
        #expect(warnings.contains("R1.1.1: blocked_by its own ancestor R1. The link means nothing."))
        #expect(warnings.contains("R1.1: blocked_by its own descendant R1.1.2. The link means nothing."))
    }

    @Test func aLinkBetweenCousinsDrawsNoWarning() {
        let store = plan { $0["R1.1.1"]?.blockedBy = ["R1.2"] }
        #expect(!store.check().warnings.contains { $0.contains("means nothing") })
    }

    @Test(arguments: [ItemStatus.open, .done, .deferred])
    func otherTargetsAreNotStale(status: ItemStatus) {
        let store = plan {
            $0["R1.2"]?.status = status
            $0["R1.1.1"]?.blockedBy = ["R1.2"]
        }
        #expect(!store.check().warnings.contains { $0.contains("stale") })
    }
}
