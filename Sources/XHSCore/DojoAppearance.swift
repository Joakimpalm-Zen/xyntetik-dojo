import Foundation

/// Both desktops save the choice. Each window observes its desktop while following the system.
public enum DojoAppearance: String, CaseIterable, Sendable {
    case system, light, dark

    public var title: String {
        switch self {
        case .system: "Match system"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    public static func load(from paths: StatePaths) -> Self {
        let file = paths.root.appendingPathComponent("appearance")
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return .system }
        return Self(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .system
    }

    public func save(to paths: StatePaths) throws {
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        guard SavedPanes.writePrivate(Data((rawValue + "\n").utf8), to: paths.root.appendingPathComponent("appearance"), tempPrefix: "appearance") else {
            throw CocoaError(.fileWriteUnknown)
        }
    }
}
