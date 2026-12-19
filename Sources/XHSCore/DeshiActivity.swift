import Foundation

/// A private, bounded snapshot of the current Deshi turn. It carries no prompt,
/// command or file contents. A turn ending says nothing about a Bocka item's status.
public struct DeshiActivity: Equatable, Sendable {
    public enum Mode: String, Sendable {
        case plan, manual, auto
        case acceptEdits = "accept-edits", autoReview = "auto-review"
    }
    public enum Stop: String, Sendable {
        case turnEnded = "turn_ended", cancelled, error, blocked, incomplete, exit
    }
    public enum Decision: String, Sendable {
        case once = "allow_once", scope = "allow_scope", session = "allow_session", deny
    }
    public enum Status: String, Sendable {
        case success, changed, rewritten, unchanged, invalid, refused, failed, cancelled, interrupted
    }
    public struct Request: Equatable, Sendable {
        public let id: UUID
        public let tool: String
        public let paths: [String]
        public let morePaths: Bool
    }

    public private(set) var mode: Mode?
    public private(set) var unattended = false
    public private(set) var run: UUID?
    public private(set) var pending: Request?
    public private(set) var decision: Decision?
    public private(set) var status: Status?
    public private(set) var changedPaths: [String] = []
    public private(set) var morePaths = false
    public private(set) var stop: Stop?

    public var notice: String? {
        if let pending { return "Review \(pending.tool) in the terminal" }
        switch stop {
        case .cancelled: return "Turn cancelled"
        case .error: return "Turn failed"
        case .blocked: return "Turn blocked"
        case .incomplete: return "Turn incomplete"
        default: return nil
        }
    }

    static func positiveInteger(_ value: Any?) -> Int64? {
        // JSON true bridges to 1 and int64Value truncates fractional numbers.
        guard let number = value as? NSNumber, String(cString: number.objCType) != "c",
              let exact = Int64(number.stringValue), exact > 0 else { return nil }
        return exact
    }

    static func uuid(_ value: Any?) -> UUID? {
        guard let text = value as? String, text.utf8.count == 36,
              let id = UUID(uuidString: text), id.uuidString.lowercased() == text else { return nil }
        return id
    }

    /// The bus checks the sender, assignment and sequence before applying this observation.
    mutating func observe(_ name: String, _ event: [String: Any], tokens: [String], desktop: Bool = false) {
        let mode = (event["permission_mode"] as? String).flatMap(Mode.init(rawValue:))
        let run = Self.uuid(event["run_id"])
        switch name {
        case "SessionStart":
            self = Self()
            self.mode = mode
            unattended = event["unattended"] as? Bool == true
        case "UserPromptSubmit":
            self = Self(mode: mode ?? self.mode, unattended: unattended, run: run)
        case "Stop":
            pending = nil
            // Shutdown sends a second Stop after the turn has reported its outcome.
            if let raw = event["stop_kind"] as? String, let outcome = Stop(rawValue: raw),
               outcome != .exit || stop == nil { stop = outcome }
        default:
            guard let run, run == self.run, stop == nil else { return }
            observeTool(name, event, tokens: tokens, desktop: desktop)
        }
    }

    private mutating func observeTool(_ name: String, _ event: [String: Any], tokens: [String], desktop: Bool) {
        guard let tool = event["tool"] as? String, (1...64).contains(tool.utf8.count),
              tool.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 58, 95].contains($0) }),
              Redact.apply(tool, tokens: tokens).count == 0 else { return }
        switch name {
        case "PermissionRequest":
            guard let id = Self.uuid(event["approval_id"]) else { return }
            var paths: [String] = []
            var more = false
            Self.collectPaths(event, tool: tool, tokens: tokens, paths: &paths, more: &more)
            pending = Request(id: id, tool: tool, paths: paths, morePaths: more)
            decision = nil
        case "PermissionResolved":
            guard let pending, pending.id == Self.uuid(event["approval_id"]), pending.tool == tool,
                  desktop || event["by"] as? String == "terminal", let raw = event["decision"] as? String,
                  let answer = Decision(rawValue: raw) else { return }
            self.pending = nil
            decision = answer
        case "PostToolUse":
            pending = nil
            status = (event["status"] as? String).flatMap(Status.init(rawValue:))
            if status == .changed, event["effect"] as? String == "changed" {
                Self.collectPaths(event, tool: tool, tokens: tokens, paths: &changedPaths, more: &morePaths)
            }
        default: break
        }
    }

    // Keep joiners used in ordinary writing and emoji. Direction overrides and
    // terminal escapes must not change the apparent name or order of an edit.
    static let unsafeText = CharacterSet.controlCharacters.subtracting(CharacterSet(charactersIn: "\u{200c}\u{200d}\u{feff}"))

    static func safePath(_ path: String, tokens: [String]) -> Bool {
        (1...240).contains(path.utf8.count) &&
            !path.contains("\\") && !path.contains(":") &&
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) &&
            path.rangeOfCharacter(from: unsafeText.union(.newlines)) == nil &&
            Redact.apply(path, tokens: tokens).count == 0
    }

    /// Display names only. Never resolve a path from a hook against the file system.
    private static func collectPaths(_ event: [String: Any], tool: String, tokens: [String],
                                     paths: inout [String], more: inout Bool) {
        guard tool == "edit" || tool == "write" else { return }
        let supplied = event["paths"] as? [String] ?? []
        if supplied.count > 20 || (event["paths_omitted"] as? Int ?? 0) > 0 { more = true }
        for path in supplied.prefix(20) where !paths.contains(path) {
            guard paths.count < 20, safePath(path, tokens: tokens) else { more = true; continue }
            paths.append(path)
        }
    }
}
