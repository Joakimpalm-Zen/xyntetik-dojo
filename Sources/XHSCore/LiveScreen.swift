import SwiftTerm

extension PaneScreen {
    /// Both desktops use the live rows, without scrollback or columns outside the viewport.
    public init(snapshot: TerminalContentSnapshot) {
        let columns = snapshot.inputState.dimensions.cols
        var lines: [String] = []
        var cursorLine: Int?
        var hint = false
        var open = 0   // the columns the row before left unwritten at its right edge
        for row in snapshot.rows {
            if row.isWrapped, let line = lines.popLast() {
                if cursorLine == lines.count { hint = false }
                // The row before ran to the right edge: put back the blanks the copy trimmed off its end.
                // They are counted in columns, not in characters, since a wide character fills two. One
                // column left open before a wide character is where that character did not fit, not a blank.
                let blanks = open == 1 && row.cells.first?.width == 2 ? 0 : open
                lines.append(line + String(repeating: " ", count: blanks) + row.text)
            } else {
                lines.append(row.text)
            }
            let written = row.cells.lastIndex { !$0.text.isEmpty && $0.text != "\u{0}" }.map { $0 + max(row.cells[$0].width, 1) } ?? 0
            open = written == 0 ? 0 : max(columns - written, 0)
            if row.absoluteRow == snapshot.cursorRow {
                cursorLine = lines.count - 1
                // A fresh Claude Code prompt puts the cursor immediately after the mark
                // and space. A typed prefix with a dim completion is still a draft.
                if !row.isWrapped, snapshot.cursorColumn == 2, row.text.hasPrefix("❯\u{a0}") {
                    let body = row.cells.dropFirst(2).filter {
                        !$0.text.isEmpty && $0.text != "\u{0}" && !$0.text.allSatisfy(\.isWhitespace)
                    }
                    hint = !body.isEmpty && body.allSatisfy { $0.attribute.style.contains(.dim) }
                }
            }
        }
        self.init(lines: lines, cursorLine: cursorLine, alternate: snapshot.inputState.isAlternateBuffer)
        dimHintAtCursor = hint
    }
}
