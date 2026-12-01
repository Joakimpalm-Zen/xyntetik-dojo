import Foundation
import Testing
@testable import XHSCore

/// D76: keys the owner presses while a pane is at a permission or question prompt, or in a non-harness
/// terminal buffer, never reach the harness composer. Before, `.text` and `.history` still set `hasDraft`
/// and `typedSinceSubmit`. Once the pane returned to idle with a prompt suggestion in the composer, the
/// bus held every queued message behind that phantom draft until the owner submitted a real prompt.
@MainActor @Suite struct D76PromptInputDraftTests {
    typealias Rig = PromptHookLostTests.Rig

    private static let claudeSuggestion = ComposerShownTests.claude("❯\u{a0}Try \"write a test for Bus.swift\"")

    /// Answering a permission or question prompt with text (such as "1", "y", or a reply) must not leave a
    /// phantom draft once the pane returns to idle with a prompt suggestion in the composer.
    @Test func answeringAPromptWithTextDoesNotLeaveAPhantomDraft() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = ComposerShownTests.claudePermission(cursorOn: 1)
        rig.hook("PermissionRequest")

        // A message queues while the prompt is up.
        let reply = rig.send("status?")
        #expect(reply["delivered"] as? Bool == false)
        #expect(rig.bus.info("worker")?.queued == 1)

        // Owner answers the dialog with text and Enter.
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .submit)
        #expect(rig.bus.info("worker")?.draft == false, "text into a prompt dialog must not set draft")

        // The tool runs and finishes; Claude Code returns to idle with a suggestion on the composer row.
        rig.hook("PostToolUse")
        rig.io.screen = Self.claudeSuggestion
        rig.hook("Stop")
        rig.wait(5)

        #expect(rig.bus.info("worker")?.draft == false)
        #expect(rig.bus.info("worker")?.queued == 0)
        #expect(rig.io.typed.contains("[from: fable] status?"), "held behind a phantom draft: \(rig.io.typed.debugDescription)")
    }

    /// Navigating an interactive question menu with Up/Down (`.history`) and Enter must not leave a phantom
    /// draft either.
    @Test func navigatingAPromptWithHistoryKeysDoesNotLeaveAPhantomDraft() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = ComposerShownTests.claudePermission(cursorOn: 1)
        rig.hook("PermissionRequest")

        rig.bus.noteOwnerInput("worker", .history)
        rig.bus.noteOwnerInput("worker", .submit)
        #expect(rig.bus.info("worker")?.draft == false, "arrow keys in a prompt dialog must not set draft")

        rig.hook("PostToolUse")
        rig.io.screen = Self.claudeSuggestion
        rig.hook("Stop")

        rig.send("status?")
        rig.wait(5)

        #expect(rig.bus.info("worker")?.draft == false)
        #expect(rig.bus.info("worker")?.queued == 0)
        #expect(rig.io.typed.contains("[from: fable] status?"), "held behind a phantom draft: \(rig.io.typed.debugDescription)")
    }

    /// Keys typed while the terminal is on the non-harness buffer (e.g. an alternate-screen pager or editor)
    /// do not reach the composer and must not set `hasDraft`.
    @Test func keysOnNonHarnessBufferDoNotSetDraft() {
        let rig = Rig(kind: .claude)
        rig.io.alternate = false
        rig.io.screen = Self.claudeSuggestion
        rig.hook("Stop")

        // Switch to the alternate buffer; the owner types and scrolls inside it.
        rig.io.alternate = true
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .history)
        #expect(rig.bus.info("worker")?.draft == false)

        // Return to the harness buffer; messages go out once the quiet window passes.
        rig.io.alternate = false
        rig.io.screen = Self.claudeSuggestion
        rig.send("status?")
        rig.wait(5)

        #expect(rig.bus.info("worker")?.draft == false)
        #expect(rig.bus.info("worker")?.queued == 0)
        #expect(rig.io.typed.contains("[from: fable] status?"))
    }

    /// MUST KEEP: if the owner already had a real draft before the prompt opened, answering the prompt must
    /// preserve that draft so the bus never types onto the owner's unfinished words.
    @Test func existingDraftBeforePromptIsPreserved() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = ComposerShownTests.claude("❯\u{a0}half a thought")
        rig.bus.noteOwnerInput("worker", .text)
        #expect(rig.bus.info("worker")?.draft == true)

        rig.io.screen = ComposerShownTests.claudePermission(cursorOn: 1)
        rig.hook("PermissionRequest")
        rig.bus.noteOwnerInput("worker", .history)
        rig.bus.noteOwnerInput("worker", .text)
        rig.bus.noteOwnerInput("worker", .submit)

        rig.hook("PostToolUse")
        rig.io.screen = ComposerShownTests.claude("❯\u{a0}half a thought")
        rig.hook("Stop")
        rig.send("status?")
        rig.wait(10)

        #expect(rig.bus.info("worker")?.draft == true)
        #expect(rig.bus.info("worker")?.queued == 1)
        #expect(rig.io.written.isEmpty, "typed onto a real draft: \(rig.io.typed.debugDescription)")
    }

    /// MUST KEEP: answering a prompt still counts as owner activity for the quiet cooldown and audit log.
    @Test func promptOwnerKeysStillApplyCooldownAndAudit() {
        let rig = Rig(kind: .claude)
        rig.hook("UserPromptSubmit")
        rig.io.screen = ComposerShownTests.claudePermission(cursorOn: 1)
        rig.hook("PermissionRequest")
        rig.wait(5)

        rig.bus.noteOwnerInput("worker", .text)
        rig.hook("PostToolUse")
        rig.io.screen = Self.claudeSuggestion
        rig.hook("Stop")

        // Immediately after the owner's key, the 3-second quiet window still holds delivery.
        let reply = rig.send("status?")
        #expect(reply["delivered"] as? Bool == false)
        #expect(rig.io.written.isEmpty)

        // Once the quiet window passes, the message delivers.
        rig.wait(4)
        #expect(rig.io.typed.contains("[from: fable] status?"))

        let leftPrompt = rig.recorded("pane-state").filter { $0["was"] as? String == "prompt" }
        #expect(leftPrompt.last?["owner_keys"] as? Bool == true)
    }
}
