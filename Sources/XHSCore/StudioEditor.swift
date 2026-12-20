import Foundation

/// Capture a free CLI editor before paste, then match the echo in that same editor.
struct StudioEditor {
    let kind: HarnessKind
    let before: Composer.Look
    let alternate: Bool?

    static func message(_ text: String) -> String? {
        guard text.utf8.count <= 65536 else { return nil }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\t", with: " ")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Delivery.sanitize(normalized) == trimmed else { return nil }
        return normalized
    }

    init?(kind: HarnessKind, screen: PaneScreen, columns: Int) {
        self.kind = kind
        alternate = screen.alternate
        if kind == .pi {
            guard let look = Self.pi(screen), look.composer.isEmpty else { return nil }
            before = look
        } else {
            guard let look = Composer.look(kind: kind, lines: screen.lines, cursorLine: screen.cursorLine,
                                           alternate: alternate, columns: columns),
                  Composer.shownEmpty(kind: kind, screen: screen, columns: columns),
                  look.composer != "Waiting for startup" else { return nil }
            before = look
        }
    }

    func received(_ text: String, screen: PaneScreen, columns: Int) -> Bool {
        guard screen.alternate == alternate else { return false }
        if kind == .pi {
            guard let echo = Self.pi(screen) else { return false }
            guard echo.under == before.under else { return false }
            if Composer.sameText(echo.composer, text) { return true }
            // Pi collapses pastes over ten lines or 1000 JS string units.
            // Accept only a single numbered placeholder of the expected size.
            let prefix = "[paste #"
            guard echo.composer.hasPrefix(prefix) else { return false }
            let rest = echo.composer.dropFirst(prefix.count)
            let id = rest.prefix { $0.isASCII && $0.isNumber }
            guard !id.isEmpty, id.first != "0", id.count <= 9 else { return false }
            let suffix = rest.dropFirst(id.count)
            let lines = text.utf8.filter { $0 == 10 }.count + 1
            if lines > 10 { return suffix == " +\(lines) lines]" }
            return text.utf16.count > 1000 && suffix == " \(text.utf16.count) chars]"
        }
        return Composer.shown(kind: kind, lines: screen.lines, cursorLine: screen.cursorLine,
                              afterPaste: true, pasted: text, before: before,
                              alternate: alternate, columns: columns) == true
    }

    // Pi has no prompt glyph. Require its live cursor between both editor rules,
    // a short, populated status footer and no dialog hints.
    private static func pi(_ screen: PaneScreen) -> Composer.Look? {
        let lines = screen.lines.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let cursor = screen.cursorLine, lines.indices.contains(cursor),
              let bottom = lines.indices.last(where: { Composer.isRuledLine(lines[$0]) }),
              let top = lines[..<bottom].lastIndex(where: Composer.isRuledLine),
              top < cursor, cursor < bottom, bottom - top <= Composer.shownFootRows else { return nil }
        let footer = Array(lines.dropFirst(bottom + 1).filter { !$0.isEmpty })
        guard (1...4).contains(footer.count), footer.contains(where: { $0.contains("%") }),
              !footer.contains(where: { line in Composer.dialogKeyHints.contains { line.lowercased().contains($0) } })
        else { return nil }
        return Composer.Look(composer: lines[(top + 1)..<bottom].joined(), under: footer)
    }
}

/// Live display only. Do not copy hook envelopes, tool arguments or reasoning into the feed.
public struct StudioEntry {
    public enum Kind { case reply, tool, peer }
    public let kind: Kind
    public let text: String
    fileprivate var failed = false

    init(delivered: String, tokens: [String]) {
        kind = .peer
        text = Redact.apply(delivered, tokens: tokens).text
    }

    init?(_ event: [String: Any], tokens: [String]) {
        let raw: String
        switch event["hook_event_name"] as? String {
        case "Stop":
            guard let reply = event["last_assistant_message"] as? String, reply.utf8.count <= 32768 else { return nil }
            kind = .reply
            raw = reply
        case "PostToolUse", "PostToolUseFailure":
            guard let name = (event["tool_name"] ?? event["tool"]) as? String, name.utf8.count <= 96,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || "_.:-".contains($0) }) else { return nil }
            kind = .tool
            failed = event["hook_event_name"] as? String == "PostToolUseFailure"
                || ["failed", "refused", "invalid"].contains(event["status"] as? String ?? "")
            raw = Self.activityLabel(name, event)
        default: return nil
        }
        text = Redact.apply(Delivery.sanitize(raw), tokens: tokens).text
        if text.isEmpty { return nil }
    }

    // Classify a simple invocation without returning any command text, path,
    // input or result. Ambiguous wrappers stay generic.
    private static func activityLabel(_ name: String, _ event: [String: Any]) -> String {
        guard ["bash", "shell", "exec_command"].contains(name.lowercased()) else { return name }
        guard let input = event["tool_input"] as? [String: Any],
              let command = (input["command"] ?? input["cmd"]) as? String, command.utf8.count <= 8192,
              command.rangeOfCharacter(from: CharacterSet(charactersIn: "\n\r;&|\u{60}$")) == nil else { return "Shell command" }
        let words = command.split(maxSplits: 2, whereSeparator: \.isWhitespace)
        let verb = words.count > 1 ? words[1] : ""
        switch words.first {
        case "git":
            switch verb {
            case "status": return "Git status"
            case "diff": return "Git diff"
            case "log", "show": return "Git history"
            default: return "Git"
            }
        case "cargo", "swift", "npm", "make":
            switch verb {
            case "test": return "Tests"
            case "build": return "Build"
            case "check", "clippy", "lint": return "Code checks"
            default: return "Shell command"
            }
        case "pytest": return "Tests"
        case "grep", "rg", "find": return "Search"
        case "ls", "tree": return "List files"
        case "cat", "head", "tail": return "Read file"
        default: return "Shell command"
        }
    }
}

/// A run of tools occupies a single entry in Studio's bounded history.
/// Keep counts, never commands. A new message always starts a new group.
public struct StudioActivity {
    private var counts: [(name: String, count: Int)] = []
    private var total = 0
    private var failures = 0
    private var last = ""

    public init() {}

    public mutating func record(_ entry: StudioEntry) {
        guard entry.kind == .tool else { self = StudioActivity(); return }
        total += 1
        if entry.failed { failures += 1 }
        last = entry.text
        if let index = counts.firstIndex(where: { $0.name == last }) {
            counts[index].count += 1
        } else if counts.count < 8 {
            counts.append((last, 1))
        } else if counts.count == 8 {
            counts.append(("Other tools", 1))
        } else {
            counts[8].count += 1
        }
    }

    public var replacing: Bool { total > 1 }
    public var title: String {
        let summary: String
        if total <= 1 { summary = last }
        else if counts.count == 1 && last == "Shell command" { summary = "\(total) shell commands" }
        else { summary = "\(total) tool calls · " + last }
        return failures == 0 ? summary : summary + " · \(failures) failed"
    }
    public var details: String {
        counts.map { name, count in
            let label = name == "Shell command" && count > 1 ? "Shell commands" : name
            return label + " × " + String(count)
        }.joined(separator: "\n")
    }
}
