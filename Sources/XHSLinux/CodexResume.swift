import Foundation
import Glibc
import XHSCore

/// Codex can stop sending hooks after an in-terminal /resume. Before tearing down
/// the PTY, a single open rollout can identify a missing session. Never choose by
/// recency or working directory: two panes often share both.
enum CodexResume {
    @MainActor static func recover(_ name: String, bus: Bus, lookup: () -> String?) -> Bool {
        guard let pane = bus.info(name), pane.kind == .codex, pane.host.isEmpty, pane.state != .exited,
              bus.sessionId(name) == nil, let id = lookup(), SessionId.isValid(id) else { return false }
        bus.setSession(name, id)
        return true
    }

    static func session(pid: Int32, proc: String = "/proc", home: String? = nil) -> String? {
        guard pid > 1 else { return nil }
        let process = "\(proc)/\(pid)"
        let fm = FileManager.default
        guard let exe = try? fm.destinationOfSymbolicLink(atPath: process + "/exe"),
              exe.hasSuffix("/codex"),
              let status = try? String(contentsOfFile: process + "/status", encoding: .utf8),
              status.split(separator: "\n").contains("PPid:\t\(getpid())"),
              let fds = try? fm.contentsOfDirectory(atPath: process + "/fd") else { return nil }

        let root = home ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        guard root.hasPrefix("/") else { return nil }
        let sessions = URL(fileURLWithPath: root).appendingPathComponent("sessions").path + "/"
        var found: String?
        for fd in fds {
            // Read only kernel metadata, never the contents of a conversation.
            guard let path = try? fm.destinationOfSymbolicLink(atPath: process + "/fd/" + fd),
                  path.hasPrefix(sessions), path.hasSuffix(".jsonl"),
                  URL(fileURLWithPath: path).lastPathComponent.hasPrefix("rollout-") else { continue }
            guard let info = try? String(contentsOfFile: process + "/fdinfo/" + fd, encoding: .utf8),
                  let field = info.split(separator: "\n").first(where: { $0.hasPrefix("flags:") }),
                  let flags = UInt32(field.dropFirst(6).trimmingCharacters(in: .whitespaces), radix: 8)
            else { return nil }
            guard flags & UInt32(O_APPEND) != 0, flags & UInt32(O_ACCMODE) != UInt32(O_RDONLY) else { continue }
            let parts = path.dropFirst(sessions.count).split(separator: "/")
            guard parts.count == 4, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
                  parts[0...2].allSatisfy({ Int($0) != nil }),
                  parts[3].hasPrefix("rollout-\(parts[0])-\(parts[1])-\(parts[2])T") else { return nil }
            // rollout-YYYY-MM-DDTHH-MM-SS-<uuid>.jsonl
            let stem = parts[3].dropLast(".jsonl".count)
            guard stem.count == "rollout-YYYY-MM-DDTHH-MM-SS-".count + 36 else { return nil }
            let id = String(stem.suffix(36))
            guard UUID(uuidString: id) != nil, found == nil || found == id else { return nil }
            found = id
        }
        return found
    }
}
