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
            return Composer.sameText(echo.composer, text) && echo.under == before.under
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
