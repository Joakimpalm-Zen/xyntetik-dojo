import Foundation
import Testing
@testable import XHSCore

@MainActor @Suite struct CompactTests {
    typealias Rig = PromptHookLostTests.Rig

    func rig(_ kind: HarnessKind) -> Rig {
        let r = Rig(kind: kind, submitDelay: 0.15)
        r.bus.setCoordinator("fable")
        if kind == .deshi { r.io.screen = deshi("") }
        return r
    }

    func deshi(_ text: String) -> String {
        "──────────────────\n❯ \(text)\n──────────────────\nDeshi · local · ctx 1k/8k"
    }

    func compact(_ r: Rig) -> Int {
        r.bus.handle(path: "/send", token: r.sender, body: body(["pane": "worker", "text": "/compact"])).status
    }

    @Test(arguments: [HarnessKind.pi, .deshi])
    func aCoordinatorCompactsTheIdleWorkerAlone(_ kind: HarnessKind) {
        let r = rig(kind)
        r.io.bracketedPasteEnabled = true
        #expect(compact(r) == 200)
        #expect(r.io.written == [Delivery.bytes("/compact", bracketedPaste: true)])
        if kind == .deshi { r.io.screen = deshi("/compact") }
        r.fire()
        #expect(r.enters == 1)
        let record = r.recorded("send").last
        #expect(record?["action"] as? String == "compact")
        #expect(record?["from"] as? String == "fable")
        #expect(record?["pane"] as? String == "worker")
        #expect(r.recorded("deliver").count == 1)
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
