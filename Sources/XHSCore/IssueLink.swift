import Foundation

/// A task stays attached to the plan it came from, even when the owner opens another plan.
public struct IssueLink: Codable, Equatable, Sendable {
    public let id: String
    public let store: String
    /// Minted once when opening a worker. Earlier saved panes have only the store and item.
    public let assignment: UUID?

    public init(id: String, store: String, assignment: UUID? = nil) {
        self.id = id
        self.store = store
        self.assignment = assignment
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        store = try c.decode(String.self, forKey: .store)
        assignment = try? c.decode(UUID.self, forKey: .assignment)
    }

    public func assigned() -> Self {
        assignment == nil ? Self(id: id, store: store, assignment: UUID()) : self
    }

    public enum Worker: Equatable, Sendable {
        case new, focus(String), saved(String)
    }

    /// The plan and item identify the work, even before a worker has a session.
    public func worker(open: [(name: String, issue: IssueLink?)], saved: [SavedPane]) -> Worker {
        func matches(_ link: Self?) -> Bool { link?.store == store && link?.id == id }
        if let live = open.first(where: { matches($0.issue) }) { return .focus(live.name) }
        if let previous = saved.first(where: { matches($0.issue) }) { return .saved(previous.name) }
        return .new
    }

    nonisolated(unsafe) private static let identifier = #/[A-Za-z][A-Za-z0-9._-]*/#

    /// Only the ID goes in the prompt. No plan text, paths or remote address.
    public var valid: Bool {
        (store.hasPrefix("/") || store.hasPrefix("ssh://")) && !store.utf8.contains(0) &&
            id.wholeMatch(of: Self.identifier) != nil
    }

    public static func isCheckout(_ path: String) -> Bool {
        path.hasPrefix("/") && FileManager.default.fileExists(atPath: path + "/.git")
    }

    /// Project maps hold repository names. A matching recent directory can seed
    /// the folder chooser, but the owner still chooses the actual worktree.
    public static func suggest(repos: [String], recent: [String],
                               isCheckout: (String) -> Bool = IssueLink.isCheckout) -> String? {
        let names = Set(repos.compactMap { $0.split(separator: "/").last.map(String.init) })
        let candidates = Set(recent.filter { names.contains(($0 as NSString).lastPathComponent) && isCheckout($0) })
        return candidates.count == 1 ? candidates.first : nil
    }
}
