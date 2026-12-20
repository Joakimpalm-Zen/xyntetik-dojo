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
        case "PostToolUse":
            guard let name = (event["tool_name"] ?? event["tool"]) as? String, name.utf8.count <= 96,
                  name.allSatisfy({ $0.isLetter || $0.isNumber || "_.:-".contains($0) }) else { return nil }
            kind = .tool
            raw = name
        default: return nil
        }
        text = Redact.apply(Delivery.sanitize(raw), tokens: tokens).text
        if text.isEmpty { return nil }
    }
}
