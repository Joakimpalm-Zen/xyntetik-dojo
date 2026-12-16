import Foundation

/// One thing the owner must settle, with how much waits on it.
public struct DecisionEntry: Equatable, Sendable, Identifiable {
    public var request: OwnerRequest
    /// The open items that wait on this item.
    public var unblocks: Int
    public var id: String { request.id }
}

/// The group at the end of the queue: what the owner has handed back to talk through.
public enum DecisionQueue {
    public static let discussID = "discuss"
    public static let discussTitle = "You asked to discuss"
}

/// What the owner must settle in one part of the plan.
public struct DecisionGroup: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var entries: [DecisionEntry]
    /// The open items that wait on anything here, each counted once.
    public var unblocks: Int
}

extension Store {
    /// The open items an item holds back: what is under it, what names it in `blocked_by`, and so on
    /// from each of those. The item itself is not counted.
    public func unblocks(_ id: String) -> [Item] {
        var seen: Set<String> = [id]
        var queue = [id]
        var found: [Item] = []
        while let next = queue.popLast() {
            for item in children(of: next) + blocks(next).compactMap({ self.item($0) }) where seen.insert(item.id).inserted {
                queue.append(item.id)
                if item.status.isOpen { found.append(item) }
            }
        }
        return found
    }

    /// The owner's list by leverage: each segment's requests together, the segments and the requests
    /// in each by what they unblock, and the plan's order where that is level.
    public func decisionQueue(project: String? = nil) -> [DecisionGroup] {
        var groups: [DecisionGroup] = []
        var places: [String: Int] = [:]
        var held: [String: Set<String>] = [:]
        var talking: [DecisionEntry] = []
        for request in ownerRequests(project: project) {
            let waiting = unblocks(request.item.id)
            if request.kind == .decision, request.item.ownerDiscuss != nil {
                talking.append(DecisionEntry(request: request, unblocks: waiting.count))
                continue
            }
            let home = chain(request.item).first { $0.kind == .segment } ?? self.item(request.item.project) ?? request.item
            if places[home.id] == nil {
                places[home.id] = groups.count
                groups.append(DecisionGroup(id: home.id, title: home.title, entries: [], unblocks: 0))
            }
            groups[places[home.id]!].entries.append(DecisionEntry(request: request, unblocks: waiting.count))
            held[home.id, default: []].formUnion(waiting.map(\.id))
        }
        for index in groups.indices {
            groups[index].unblocks = held[groups[index].id]?.count ?? 0
            let order = groups[index].entries.enumerated().sorted { ($1.element.unblocks, $0.offset) < ($0.element.unblocks, $1.offset) }
            groups[index].entries = order.map(\.element)
        }
        let ranked = groups.enumerated().sorted { ($1.element.unblocks, $0.offset) < ($0.element.unblocks, $1.offset) }.map(\.element)
        guard !talking.isEmpty else { return ranked }
        return ranked + [DecisionGroup(id: DecisionQueue.discussID, title: DecisionQueue.discussTitle, entries: talking, unblocks: 0)]
    }
}
