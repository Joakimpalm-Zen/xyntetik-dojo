import Foundation

/// What an item is waiting for, or that it is free. Exactly one state, checked in the order below.
/// Every list, badge and `bocka` line reads this; docs/format.md states the rules.
public struct Readiness: Equatable, Sendable {
    public enum State: String, Sendable, CaseIterable {
        case closed
        case underClosed = "under a closed item"
        case container = "has open work below it"
        case held
        case blocked
        case needsOwner = "needs the owner"
        case inProgress = "in progress"
        case ready
    }

    public static let markerReason = "marked in the plan"

    public var state: State
    /// The item that causes this state: the item itself, or the nearest ancestor that does.
    public var source: String?
    /// The items it waits on, for a typed block.
    public var targets: [String] = []
    /// The whole reason, as `bocka show` prints it after "not ready: ".
    public var reason: String
    /// True when only a raw plan marker says so.
    public var fromMarker = false
    /// The words of `reason` before the colon, when what follows is someone's own text.
    public var lead: String?

    public var isReady: Bool { state == .ready }

    /// The state in words, with the reason when it says more: `ready`, `in progress: claimed by
    /// ...`, `held: why`. The queue lists each item's state with it.
    public var stateLine: String {
        if isReady { return "ready" }
        return reason.hasPrefix(state.rawValue) ? reason : "\(state.rawValue): \(reason)"
    }

    /// The reason without the text that follows the lead.
    public var short: String { lead ?? reason }

    /// The hold or the question the reason ends with.
    public var text: String? { lead.map { String(reason.dropFirst($0.count + 2)) } }

    public var target: String? { targets.first }

    /// A card's badge: what holds it, and from where when that is another item. Nil unless the state
    /// is one that waits. `id` is the item the badge sits on.
    public func badge(on id: String, name: (String) -> String = { $0 }) -> String? {
        let word: String
        let join: String
        switch state {
        case .held: (word, join) = ("held", "by")
        case .blocked: (word, join) = ("blocked", "via")
        case .needsOwner: (word, join) = ("owner", "via")
        default: return nil
        }
        guard let source, source != id else { return word }
        return "\(word) \(join) \(name(source))"
    }
}

/// A ready item, with what its text still names as open: one of those may be an undeclared blocker.
public struct ReadyEntry: Equatable, Sendable, Identifiable {
    public var item: Item
    public var openMentions: [String]
    public var id: String { item.id }
}

public struct ReadyList: Equatable, Sendable {
    /// The ready items of the owner's priority queue, in its order, reviewed or not: the owner
    /// putting an item there is the read. They are not repeated in the groups below.
    public var priority: [ReadyEntry] = []
    public var reviewed: [ReadyEntry] = []
    /// Ready by the checkbox alone: an item nobody has reviewed may be closed or held in its text.
    public var notReviewed: [ReadyEntry] = []

    public init() {}

    public var count: Int { priority.count + reviewed.count + notReviewed.count }

    /// What to pick up first: the queue's ready items, then the reviewed in plan order.
    public var pickOrder: [ReadyEntry] { priority + reviewed }

    /// One line for whatever shows the unreviewed group.
    public static let notReviewedWarning = "Not reviewed: these may be closed or held in their text."
}

/// One thing only the owner can settle, on the item that asks it.
public struct OwnerRequest: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case decision, action, marker
    }

    public var item: Item
    public var kind: Kind
    public var text: String
    /// Set when the item is also held or blocked, since the request may have to wait for that.
    public var alsoWaiting: Readiness?
    public var id: String { "\(item.id)/\(kind.rawValue)" }
}

extension ItemStatus {
    /// A blocked_by target with this status still blocks. Retired, done, declined and killed do not.
    public var blocksDependents: Bool { isOpen || self == .deferred }

    /// Work under an item with this status is off the table. Done is not here: an open child under
    /// a done item is an inconsistency that `bocka check` reports, and it must stay visible.
    public var hidesChildren: Bool { self == .declined || self == .deferred || self == .killed }
}

extension Item {
    /// A marker counts until someone clears it. Ticking Reviewed does not: nothing may stop holding
    /// an item as a side effect of a checkbox.
    func hasMarker(_ marker: String) -> Bool { markers.contains(marker) }

    /// What this item asks of the owner itself, the typed fields first.
    var ownerAsks: [(kind: OwnerRequest.Kind, text: String)] {
        var asks: [(OwnerRequest.Kind, String)] = []
        if let ownerDecision { asks.append((.decision, ownerDecision)) }
        if let ownerAction { asks.append((.action, ownerAction)) }
        if asks.isEmpty, hasMarker("owner") { asks.append((.marker, Readiness.markerReason)) }
        return asks
    }
}

extension Store {
    /// The item, then its ancestors, nearest first.
    func chain(_ item: Item) -> [Item] {
        [item] + ancestors(of: item.id).reversed().compactMap { self.item($0) }
    }

    /// The readiness of one item. See `Readiness.State` for the order.
    public func readiness(of item: Item) -> Readiness {
        if !item.status.isOpen {
            return Readiness(state: .closed, source: item.id, reason: "closed: \(item.status.rawValue)")
        }
        if let holder = chain(item).dropFirst().first(where: { $0.status.hidesChildren }) {
            return Readiness(state: .underClosed, source: holder.id, reason: "under \(holder.id), which is \(holder.status.rawValue)")
        }
        if let child = children(of: item.id).first(where: { $0.status.isOpen }) {
            return Readiness(state: .container, source: child.id, reason: "has open work below it, starting with \(child.id)")
        }
        if item.kind == .project {
            return Readiness(state: .container, source: item.id, reason: "a project is not picked up itself")
        }
        if item.kind == .segment, hasOrHadChildren(item) {
            return Readiness(state: .container, source: item.id, reason: "a segment with items under it is not picked up itself")
        }
        if let cause = waiting(item) { return cause }
        // Not inherited: a claim covers the item it is on, not what is under it.
        if let name = item.claimedBy {
            return Readiness(state: .inProgress, source: item.id, reason: "claimed by \(name) since \(item.claimed ?? "an unknown date")")
        }
        return Readiness(state: .ready, reason: "ready")
    }

    public func readiness(of id: String) -> Readiness? { item(id).map { readiness(of: $0) } }

    /// Children of any status, or a retired ID below it: what the archive took away still makes it a
    /// header. A segment that never had any is a leaf and holds the work itself.
    private func hasOrHadChildren(_ item: Item) -> Bool {
        let below = item.id + "."
        return !children(of: item.id).isEmpty || retired.files.keys.contains { $0.hasPrefix(below) }
    }

    /// What holds an open item back, whether or not it has open work below it: a held category with
    /// open children is still held, and its card says so. Nil on a closed item and on a free one.
    public func waitingCause(of item: Item) -> Readiness? {
        let state = readiness(of: item).state
        return state == .closed || state == .underClosed ? nil : waiting(item)
    }

    private func waiting(_ item: Item) -> Readiness? {
        let chain = chain(item)
        return held(item, chain) ?? blocked(item, chain) ?? owner(item, chain)
    }

    private func held(_ item: Item, _ chain: [Item]) -> Readiness? {
        for holder in chain {
            let lead = holder.id == item.id ? "held" : "held by \(holder.id)"
            if let hold = holder.hold {
                return Readiness(state: .held, source: holder.id, reason: "\(lead): \(hold)", lead: lead)
            }
            if holder.hasMarker("hold") {
                return Readiness(state: .held, source: holder.id, reason: "\(lead): \(Readiness.markerReason)", fromMarker: true, lead: lead)
            }
        }
        return nil
    }

    private func blocked(_ item: Item, _ chain: [Item]) -> Readiness? {
        let inside = Set(chain.map(\.id))
        for holder in chain {
            let lead = holder.id == item.id ? "blocked by" : "\(holder.id) is blocked by"
            let targets = openTargets(of: holder, inside: inside)
            if let id = targets.first, let target = self.item(id) {
                return Readiness(state: .blocked, source: holder.id, targets: targets, reason: "\(lead) \(id), which is \(target.status.rawValue)")
            }
            if holder.hasMarker("blocked") {
                let text = holder.id == item.id ? "blocked" : "blocked via \(holder.id)"
                return Readiness(state: .blocked, source: holder.id, reason: "\(text): \(Readiness.markerReason)", fromMarker: true)
            }
        }
        return nil
    }

    /// The blocked_by targets of an item that still block. A target that contains the item waiting
    /// can never close first, so it cannot make it wait.
    func openTargets(of holder: Item, inside: Set<String>) -> [String] {
        holder.blockedBy.filter { !inside.contains($0) && self.item($0)?.status.blocksDependents == true }
    }

    private func owner(_ item: Item, _ chain: [Item]) -> Readiness? {
        for holder in chain {
            guard let ask = holder.ownerAsks.first else { continue }
            let lead = holder.id == item.id ? "needs the owner" : "needs the owner via \(holder.id)"
            return Readiness(state: .needsOwner, source: holder.id, reason: "\(lead): \(ask.text)", fromMarker: ask.kind == .marker, lead: lead)
        }
        return nil
    }

    /// The plan's order, which is the priority: projects by rank, then depth first by rank.
    public func planOrder(project: String? = nil) -> [Item] {
        var found: [Item] = []
        var seen: Set<String> = []
        func walk(_ item: Item) {
            guard seen.insert(item.id).inserted else { return }
            found.append(item)
            for child in children(of: item.id) { walk(child) }
        }
        for root in projects where project == nil || project == root.id { walk(root) }
        return found
    }

    /// The IDs an item's text names that are still open and could be blockers nobody declared. Its
    /// own ancestors and descendants are left out: they are open because of it, or it because of them.
    public func openMentions(of item: Item) -> [String] {
        let family = Set(ancestors(of: item.id) + subtree(of: item.id).map(\.id))
        return item.mentions.filter { !family.contains($0) && self.item($0)?.status.isOpen == true }
    }

    /// The owner's priority queue, the open items with a place in it, first place first. It
    /// holds whatever the owner put there, ready or not; only a close takes an item out by itself.
    public func priorityQueue(project: String? = nil) -> [Item] {
        items.filter { $0.priority != nil && $0.status.isOpen && (project == nil || $0.project == project) }
            .sorted { ($0.priority ?? 0, $0.id) < ($1.priority ?? 0, $1.id) }
    }

    /// The item's place in the priority queue, counting from 1, or nil when it is not queued.
    public func queuePosition(of id: String) -> Int? {
        priorityQueue().firstIndex { $0.id == id }.map { $0 + 1 }
    }

    /// What can be picked up now: the priority queue's ready items in its order, then the rest in
    /// plan order, the reviewed apart. With `runsOn`, only items whose `runs_on` is empty or names it.
    public func readyList(project: String? = nil, runsOn: String? = nil) -> ReadyList {
        var list = ReadyList()
        for item in planOrder(project: project) where readiness(of: item).isReady {
            if let runsOn, !item.runsOn.isEmpty, !item.runsOn.contains(runsOn) { continue }
            let entry = ReadyEntry(item: item, openMentions: openMentions(of: item))
            if item.priority != nil {
                list.priority.append(entry)
            } else if item.reviewed {
                list.reviewed.append(entry)
            } else {
                list.notReviewed.append(entry)
            }
        }
        list.priority.sort { ($0.item.priority ?? 0, $0.id) < ($1.item.priority ?? 0, $1.id) }
        return list
    }

    /// Open items whose owner action came back with a problem, in plan order: the coordinator's list.
    public func ownerProblems(project: String? = nil) -> [Item] {
        planOrder(project: project).filter { $0.ownerProblem != nil && $0.status.isOpen }
    }

    /// What the owner must settle, on the items that ask it and not on everything inheriting it: a
    /// category with open children asks here once, though its state is that it has work below it.
    public func ownerRequests(project: String? = nil) -> [OwnerRequest] {
        var requests: [OwnerRequest] = []
        for item in planOrder(project: project) {
            let state = readiness(of: item).state
            if state == .closed || state == .underClosed { continue }
            let waiting = waitingCause(of: item).flatMap { $0.state == .needsOwner ? nil : $0 }
            for ask in item.ownerAsks {
                requests.append(OwnerRequest(item: item, kind: ask.kind, text: ask.text, alsoWaiting: waiting))
            }
        }
        return requests
    }

    /// Everything claimed, in plan order, workable or not.
    public func claims(project: String? = nil) -> [Item] {
        planOrder(project: project).filter { $0.claimedBy != nil }
    }

    /// Open work in one of the given states, in plan order, with the reason of each.
    public func items(in state: Readiness.State, project: String? = nil) -> [(item: Item, readiness: Readiness)] {
        planOrder(project: project).compactMap { item in
            let readiness = readiness(of: item)
            return readiness.state == state ? (item, readiness) : nil
        }
    }
}
