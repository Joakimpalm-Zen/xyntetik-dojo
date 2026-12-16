import Foundation

/// One line of the command menu: something to run, or somewhere to go.
public struct PaletteEntry: Equatable, Sendable, Identifiable {
    public enum Target: Equatable, Sendable {
        case action(String), item(String), note(String)
    }

    public var target: Target
    public var title: String
    /// The ID of an item, or nothing.
    public var detail: String?
    /// The key that does the same, as a hint.
    public var key: String?

    public init(target: Target, title: String, detail: String? = nil, key: String? = nil) {
        self.target = target
        self.title = title
        self.detail = detail
        self.key = key
    }

    public var id: String { "\(target)" }
}

public enum Palette {
    public static let limit = 12

    /// With no query, the actions. With one, the actions whose title has every word, then items, then notes.
    public static func results(_ query: String, actions: [PaletteEntry], store: Store) -> [PaletteEntry] {
        let words = query.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return Array(actions.prefix(limit)) }
        let found = actions.filter { entry in words.allSatisfy { entry.title.localizedCaseInsensitiveContains($0) } }
        let items = store.search(query).map { PaletteEntry(target: .item($0.id), title: $0.title, detail: $0.id) }
        let notes = store.searchNotes(query).map { PaletteEntry(target: .note($0.name), title: $0.title, detail: "Note") }
        return Array((found + items + notes).prefix(limit))
    }
}

extension ItemStatus {
    /// The single key that sets this status on the selected row.
    public var key: String {
        switch self {
        case .open: return "o"
        case .partial: return "p"
        case .done: return "d"
        case .declined: return "x"
        case .deferred: return "f"
        case .killed: return "k"
        }
    }

    public static func forKey(_ key: String) -> ItemStatus? { allCases.first { $0.key == key } }
}
