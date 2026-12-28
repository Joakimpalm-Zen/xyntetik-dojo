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

import Foundation

extension TerminalContentSnapshot {
    public var usedCells: [Int] {
        rows.map { row in
            row.cells.lastIndex { !$0.text.isEmpty && $0.text != "\u{0}" && $0.text != " " }.map { $0 + max(row.cells[$0].width, 1) } ?? 0
        }
    }
}

public enum TerminalLink {
    public static func opensDirectly(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
    }
}

/// One filter per terminal. Finish any partial control sequence before reusing a pane.
@MainActor public final class OutputStreamFilter {
    private var carry: [UInt8] = []
    private var sequence: [UInt8] = []
    private var flush: DispatchWorkItem?
    public init() {}

    public func receive(_ bytes: [UInt8], present: @escaping ([UInt8]) -> Void) {
        flush?.cancel()
        let repainted = Repaint.apply(bytes, carry: &sequence)
        let out = Highlight.tagged(repainted, carry: &carry, color: Highlight.tagColor)
        if !out.isEmpty { present(out) }
        guard !carry.isEmpty || !sequence.isEmpty else { flush = nil; return }
        let work = DispatchWorkItem { [weak self] in self?.finish(present) }
        flush = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    public func finish(_ present: ([UInt8]) -> Void) {
        flush?.cancel()
        flush = nil
        let tail = carry + sequence
        carry = []
        sequence = []
        if !tail.isEmpty { present(tail) }
    }
}

extension LocalProcess {
    /// A role change reuses the process object, so releasing it cannot provide SwiftTerm's usual escalation.
    /// The caller cancels the deadline in the exit callback before starting the replacement.
    @MainActor public func stopForMove() -> Task<Void, Never> {
        let pid = shellPid
        terminate()
        return Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, pid > 0, self?.shellPid == pid else { return }
            _ = kill(pid, SIGKILL)
        }
    }
}
