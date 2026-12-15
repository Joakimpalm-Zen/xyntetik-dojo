import Foundation
import SwiftTerm
import Testing
@testable import XHSCore

@MainActor @Suite struct ClaudeHintTests {
    final class Replies: TerminalDelegate {
        var answers = [[UInt8]]()
        func send(source: Terminal, data: ArraySlice<UInt8>) { answers.append(Array(data)) }
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
    }

    // The first complete prompt from the recorded 105 by 14 Claude Code session.
    func fresh() throws -> PaneScreen {
        let path = repoRoot.appendingPathComponent("Tests/XHSAppTests/Fixtures/claude-2.1.326-renamed-capped.bin")
        let bytes = try Data(contentsOf: path)
        let replies = Replies()
        let terminal = Terminal(delegate: replies, options: TerminalOptions(cols: 105, rows: 14))
        terminal.feed(buffer: Array(bytes.prefix(1300))[...])
        for answer in replies.answers { #expect(OwnerInput.key(answer[...]) == .reply) }
        let snapshot = terminal.contentSnapshot(region: .history(maximumScrollbackRows: 0))
        return PaneScreen(snapshot: snapshot)
    }

    @Test func aHintAfterClearingADraftLetsTheQueueGo() throws {
        let screen = try fresh()
        let rig = PromptHookLostTests.Rig(kind: .claude, submitDelay: 0.15)
        #expect(screen.dimHintAtCursor)
        rig.io.snapshot = screen
        rig.bus.noteOwnerInput("worker", .text)
        #expect(rig.send("report")["delivered"] as? Bool == false)
        rig.wait(4)
        #expect(rig.io.typed.contains("[from: fable] report"))
    }

    @Test func theSameWordsWithoutDimCellsRemainADraft() throws {
        let screen = try fresh()
        let plain = PaneScreen(lines: screen.lines, cursorLine: screen.cursorLine)
        #expect(!Composer.shownEmpty(kind: .claude, screen: plain))
        #expect(!Composer.shownEmpty(kind: .agy, screen: screen))
        var dialog = screen
        dialog.lines.append("  Press Enter to confirm")
        #expect(!Composer.shownEmpty(kind: .claude, screen: dialog))
    }
}
