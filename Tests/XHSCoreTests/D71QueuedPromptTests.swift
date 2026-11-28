import Foundation
import Testing
@testable import XHSCore

/// D71: the owner sends a prompt to a pane that is working. Claude Code queues it and says so in the
/// composer's row ("Press up to edit queued messages"), which it draws only in a composer that holds no
/// typed text. The owner's words have left the composer, so a message from another pane can go in behind
/// them, as into any working pane. Before, the draft hold stayed until Claude Code took the prompt from its
/// queue, which can be the rest of a long turn: on 2026-11-28 three messages to a pane waited that way and
/// the bus said "the owner has unsent text".
///
/// The screens are those of D39ReviewTests, read off real panes on 2026-11-17.
@MainActor @Suite struct D71QueuedPromptTests {
    typealias Rig = PromptHookLostTests.Rig

    /// A pane at work, the owner's prompt typed and sent, and queued by Claude Code.
    private func queued() -> Rig {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = D39ReviewTests.claudeTaken
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .submit)
        rig.io.screen = D39ReviewTests.claudeQueued
        return rig
    }

    @Test func aMessageGoesInBehindTheOwnersQueuedPrompt() {
        let rig = queued()
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.typed.contains("[from: fable] status?"), "held behind a prompt that was sent: \(rig.io.typed.debugDescription)")
        #expect(rig.bus.info("worker")?.draft == false)
    }

    /// MUST KEEP: the owner presses Up to edit what is queued. That is a key after their Enter, and the
    /// composer holds their words again: nothing is typed onto them.
    @Test func aKeyAfterTheEnterIsADraftAgain() {
        let rig = queued()
        rig.bus.noteOwnerInput("worker", .history)
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.written.isEmpty, "typed after the owner's key: \(rig.io.typed.debugDescription)")
        #expect(rig.bus.info("worker")?.draft == true)
    }

    /// MUST KEEP: the same for a character typed after the Enter, whatever the row still says.
    @Test func textAfterTheEnterIsADraftAgain() {
        let rig = queued()
        rig.bus.noteOwnerInput("worker", .text)
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.written.isEmpty)
        #expect(rig.bus.info("worker")?.draft == true)
    }

    /// MUST KEEP: the row counts only after the owner's Enter. Text typed and not sent, under a row that
    /// says an earlier message is queued, is a draft.
    @Test func textThatWasNotSentIsHeldUnderTheQueuedRow() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = D39ReviewTests.claudeQueued
        rig.bus.noteOwnerInput("worker", .text)
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.written.isEmpty)
        #expect(rig.bus.info("worker")?.draft == true)
    }

    /// MUST KEEP: a sent prompt whose composer shows other words (a completion the Enter accepted) is held.
    @Test func anEnterThatLeftWordsInTheComposerIsHeld() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = D39ReviewTests.claude("❯\u{a0}rm -rf @bu")
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .submit)
        rig.io.screen = D39ReviewTests.claude("❯\u{a0}rm -rf @build/")
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.written.isEmpty)
        #expect(rig.bus.info("worker")?.draft == true)
    }

    /// MUST KEEP: the row is Claude Code's. In another harness the same words after the mark are a draft.
    @Test func theRowIsKnownForClaudeCodeOnly() {
        let rig = Rig(kind: .agy)
        let rule = String(repeating: "─", count: 80)
        rig.io.screen = "\(rule)\n> \n\(rule)\n  agy status"
        rig.hook("Stop")
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .submit)
        rig.io.screen = "\(rule)\n> Press up to edit queued messages\n\(rule)\n  agy status"
        rig.send("status?")
        rig.wait(5)
        #expect(rig.io.written.isEmpty)
    }
}
