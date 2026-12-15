import Foundation
import SwiftTerm
import Testing
@testable import XHSCore

@MainActor @Suite struct CodexFrameTests {
    final class Replies: TerminalDelegate {
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
    }

    // Codex 0.177.4 with a local test provider and no OSC colour answers.
    func replay() throws -> (PaneScreen, PaneScreen) {
        let replies = Replies()
        let terminal = Terminal(delegate: replies, options: TerminalOptions(cols: 105, rows: 26))
        func frame(_ name: String) throws -> PaneScreen {
            let path = "Tests/XHSAppTests/Fixtures/codex-0.177.4-105x26-framed-\(name).bin"
            let data = try Data(contentsOf: repoRoot.appendingPathComponent(path))
            terminal.feed(buffer: Array(data)[...])
            return PaneScreen(snapshot: terminal.contentSnapshot(region: .history(maximumScrollbackRows: 0)))
        }
        return try (frame("start"), frame("echo"))
    }

    @Test func aFramedComposerReleasesADraftAndEchoesAPaste() throws {
        let (before, after) = try replay()
        let rig = PromptHookLostTests.Rig(kind: .codex, submitDelay: 0.15)
        rig.io.columns = 105
        rig.io.snapshot = before
        rig.bus.noteOwnerInput("worker", .text)
        _ = rig.bus.handle(path: "/send", token: rig.target, body: body(["pane": "worker", "text": "check"]))
        rig.wait(4)
        #expect(rig.io.typed == "[from: worker] check")
        rig.io.snapshot = after
        rig.fire()
        #expect(rig.enters == 1)
    }

    @Test func menuRowsOrAnIncompleteFrameStayClosed() throws {
        let (before, after) = try replay()
        let at = try #require(before.lines.lastIndex(where: { $0.hasPrefix("›") }))
        func free(_ lines: [String]) -> Bool {
            Composer.look(kind: .codex, lines: lines, cursorLine: nil, columns: 105) != nil
        }
        #expect(free(before.lines))
        #expect(!free(after.lines))
        for row in ["› 1. Yes", "› Continue?", "› /compact  summarize conversation"] {
            var lines = before.lines
            lines[at] = row
            #expect(!free(lines))
        }
        for index in [at - 1, at + 1] {
            var lines = before.lines
            lines[index].removeLast()
            #expect(!free(lines))
        }
        #expect(!free(before.lines + ["  Enter to confirm"]))
    }
}
