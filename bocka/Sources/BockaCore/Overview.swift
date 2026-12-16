import Foundation

/// One item that changed: its latest entry, and how many entries touched it.
public struct OverviewChange: Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var actor: String
    public var operation: String
    public var time: String
    public var count: Int
}

/// What the empty detail pane shows: what changed since the last look.
public struct Overview: Equatable, Sendable {
    public static let shownChanges = 30
    public static let shownRequests = 8

    public var changes: [OverviewChange] = []
    /// Items changed beyond those shown.
    public var more = 0

    public init() {}

    /// From log entries, latest first. The owner's own changes are not news, and neither is an item
    /// the plan no longer holds. With no last look it is simply the latest changes.
    public init(log: [LogEntry], since: String?, store: Store, ignoring actor: String = Actor.app) {
        var found: [OverviewChange] = []
        var places: [String: Int] = [:]
        for entry in log where entry.actor != actor {
            if let since, entry.time < since { continue }
            for id in entry.ids {
                guard let item = store.item(id) else { continue }
                if let place = places[id] {
                    found[place].count += 1
                } else {
                    places[id] = found.count
                    found.append(OverviewChange(id: id, title: item.title, actor: entry.actor,
                                                operation: entry.op.replacingOccurrences(of: "_", with: " "),
                                                time: entry.time, count: 1))
                }
            }
        }
        changes = Array(found.prefix(Overview.shownChanges))
        more = found.count - changes.count
    }
}
