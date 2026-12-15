import Foundation
import Testing
import SwiftTerm
@testable import XHSCore

@MainActor @Suite struct CompactTests {
    typealias Rig = PromptHookLostTests.Rig

    func rig(_ kind: HarnessKind) -> Rig {
        let r = Rig(kind: kind, submitDelay: 0.15)
        r.bus.setCoordinator("fable")
        if kind == .deshi { r.io.screen = deshi("") }
        else { r.io.screen = MockIO.emptied(kind) }
        return r
    }

    func deshi(_ text: String) -> String {
        "──────────────────\n❯ \(text)\n──────────────────\nDeshi · local · ctx 1k/8k"
    }

    func compact(_ r: Rig) -> Int {
        r.bus.handle(path: "/send", token: r.sender, body: body(["pane": "worker", "text": "/compact"])).status
    }

    @Test(arguments: [HarnessKind.pi, .deshi, .agy, .claude, .codex])
    func aCoordinatorCompactsTheIdleWorkerAlone(_ kind: HarnessKind) {
        let r = rig(kind)
        r.io.bracketedPasteEnabled = true
        #expect(compact(r) == 200)
        #expect(r.io.written == [Delivery.bytes("/compact", bracketedPaste: true)])
        if kind == .deshi { r.io.screen = deshi("/compact") }
        else { r.io.screen = MockIO.screen(kind, holding: "/compact") }
        r.fire()
        #expect(r.enters == 1)
        let record = r.recorded("send").last
        #expect(record?["action"] as? String == "compact")
        #expect(record?["from"] as? String == "fable")
        #expect(record?["pane"] as? String == "worker")
        #expect(r.recorded("deliver").count == 1)
    }

    @Test(arguments: [HarnessKind.claude, .codex, .agy])
    func aVisibleDraftOrDialogNeverTakesTheCommand(_ kind: HarnessKind) {
        let r = rig(kind)
        for screen in [MockIO.screen(kind, holding: "my work"), "Enter to confirm"] {
            r.io.screen = screen
            #expect(compact(r) == 409)
            #expect(r.io.written.isEmpty)
        }
    }

    // A real slash echo also brings up completions and changes the shortcuts row.
    @Test(arguments: ["claude-2.1.348", "codex-0.177.4-framed", "codex-0.177.4-blank"])
    func theCommandIsSubmittedWithTheCompletionListVisible(_ fixture: String) throws {
        let r = rig(fixture.hasPrefix("claude") ? .claude : .codex)
        r.io.columns = 105
        let replies = CodexFrameTests.Replies()
        let terminal = Terminal(delegate: replies, options: TerminalOptions(cols: 105, rows: 26))
        func show(_ state: String) throws {
            let path = "Tests/XHSAppTests/Fixtures/\(fixture)-105x26-compact-\(state).bin"
            let data = try Data(contentsOf: repoRoot.appendingPathComponent(path))
            terminal.feed(buffer: Array(data)[...])
            r.io.snapshot = PaneScreen(snapshot: terminal.contentSnapshot(region: .history(maximumScrollbackRows: 0)))
        }
        try show("start")
        #expect(compact(r) == 200)
        #expect(r.io.typed == "/compact")
        try show("echo")
        r.fire()
        #expect(r.enters == 1)
    }

    @Test func aCommandCannotWaitForALaterJobOrAnOwnerDraft() {
        for state in [PaneState.running, .prompt, .starting] {
            let r = rig(.pi)
            r.bus.setState("worker", state)
            #expect(compact(r) == 409)
            r.bus.setState("worker", .idle)
            r.wait(4)
            #expect(r.io.typed.isEmpty)
        }
        let r = rig(.deshi)
        r.bus.noteOwnerInput("worker", .text)
        #expect(compact(r) == 409)
        r.wait(5)
        #expect(r.io.typed.isEmpty)
        #expect(r.recorded("send").first?["outcome"] as? String == "refused")
    }

    @Test func coordinatorAuthorityAndExactSpellingAreRequired() {
        let r = rig(.pi)
        r.bus.setCoordinator(nil)
        #expect(compact(r) == 403)
        r.bus.setCoordinator("worker")
        #expect(compact(r) == 403)
        #expect(r.io.typed.isEmpty)
        for text in ["/compact more", " /compact", "/compact\n", "/clear", "/com\u{1b}pact"] {
            let r = rig(.pi)
            r.send(text)
            #expect(r.io.typed.hasPrefix("[from: fable] "))
        }
    }

    @Test func aChangedRoleBeforeEnterCancelsTheCommand() {
        let r = rig(.pi)
        _ = compact(r)
        r.bus.setCoordinator(nil)
        r.fire()
        #expect(r.enters == 0)
        #expect(r.recorded("drop").count == 1)
        #expect(r.bus.info("worker")?.draft == true)
    }
}
