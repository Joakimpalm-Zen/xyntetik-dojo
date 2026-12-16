import Foundation

/// A host needs a stable plan address and ID, never the temporary copy of a remote plan.
public struct WorkerItem: Sendable, Equatable {
    public let id: String
    public let store: String
    public let repos: [String]

    public init(item: Item, store: String, config: BockaConfig) {
        id = item.id
        self.store = store
        if !item.repos.isEmpty {
            repos = item.repos
            return
        }
        let map = config.dir.appendingPathComponent("evidence-repos")
        let lines = (try? String(contentsOf: map, encoding: .utf8)) ?? ""
        repos = lines.split(whereSeparator: \.isNewline).compactMap { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            return parts.count == 2 && parts[0] == item.project ? parts[1] : nil
        }
    }
}
