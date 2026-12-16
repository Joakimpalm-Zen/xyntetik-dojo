import Foundation

/// A task stays attached to the plan it came from, even when the owner opens another plan.
public struct IssueLink: Codable, Equatable, Sendable {
    public let id: String
    public let store: String
    public init(id: String, store: String) {
        self.id = id
        self.store = store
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
