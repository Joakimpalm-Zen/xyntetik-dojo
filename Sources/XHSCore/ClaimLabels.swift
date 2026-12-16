import Foundation

/// A snapshot for all local panes. Read only the fields needed for labels.
/// A missing or unreadable plan replaces the previous snapshot with no IDs.
enum ClaimLabels {
    typealias Snapshot = [String: [String]]

    private struct Response: Decodable {
        let command: String
        let schema_version: Int
        let items: [Item]

        struct Item: Decodable {
            let id: String
            let status: String
            let claimed_by: String?
        }
    }

    /// Built once each: a pattern written where it is used is built again every time that line runs,
    /// here once for every item of the plan at every read of its claims.
    private enum Pattern {
        nonisolated(unsafe) static let itemID = #/[A-Z]{1,3}[0-9]+[a-z]?(?:\.[0-9]+[a-z]?)*/#
        nonisolated(unsafe) static let itemIDInText = #/\b[A-Z]{1,3}[0-9]+[a-z]?(?:\.[0-9]+[a-z]?)*\b/#
        nonisolated(unsafe) static let more = #/\+[0-9]+/#
        nonisolated(unsafe) static let moreAtTheEnd = #/(?:^|\s)\+[0-9]+$/#
    }

    static func parse(_ data: Data) -> Snapshot? {
        guard let result = try? JSONDecoder().decode(Response.self, from: data),
              result.command == "active", result.schema_version == 1 else { return nil }
        var claims = Snapshot()
        for item in result.items where item.status == "open" {
            guard let name = item.claimed_by, !name.isEmpty,
                  item.id.wholeMatch(of: Pattern.itemID) != nil else { continue }
            claims[name, default: []].append(item.id)
        }
        return claims
    }

    /// An older Bocka sent a comma-separated list, sometimes ending in
    /// "+N". A note may add words, but cannot supply another item list.
    static func note(_ text: String) -> String? {
        if text.isEmpty { return "" }
        let withoutIDs = text.replacing(Pattern.itemIDInText, with: "")
        if withoutIDs == text, text.wholeMatch(of: Pattern.more) == nil { return text }
        let remainder = withoutIDs.replacing(Pattern.moreAtTheEnd, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,·:-"))
        return remainder.isEmpty ? nil : remainder
    }

    static func read() -> Snapshot? {
        // GUI apps need not inherit the login shell's PATH.
        let env = ProcessInfo.processInfo.environment
        let path = (env["PATH"] ?? "").components(separatedBy: ":").filter { $0.hasPrefix("/") }
        let directories = path + [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        guard let program = directories.map({ $0 + "/bocka" }).first(where: FileManager.default.isExecutableFile) else { return nil }
        return read(program, environment: env)
    }

    static func read(_ program: String, environment: [String: String], timeout: TimeInterval = 5) -> Snapshot? {
        guard let child = Launcher.Detached(program, ["active", "--json"],
                        environment: environment.filter { !$0.key.hasPrefix("DOJO_") }) else { return nil }
        child.ifStillThere(after: timeout) { $0.stop() }
        var data = Data()
        do {
            while let part = try child.output.read(upToCount: 65536), !part.isEmpty {
                guard data.count + part.count <= 16 * 1024 * 1024 else { child.stop(); return nil }
                data.append(part)
            }
        } catch { child.stop(); return nil }
        child.outputEnded()
        return child.exitCode() == 0 ? parse(data) : nil
    }
}
