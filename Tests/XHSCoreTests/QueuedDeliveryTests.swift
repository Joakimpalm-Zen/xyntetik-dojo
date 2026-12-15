import Foundation
import Testing
@testable import XHSCore

@MainActor @Suite struct QueuedDeliveryTests {
    typealias Rig = PromptHookLostTests.Rig

    func ids(_ rig: Rig, _ op: String) -> [String] {
        rig.recorded(op).flatMap { $0["message_ids"] as? [String] ?? [] }
    }

    @Test func aHoldBehindOwnerTextEndsOnlyOnTheMessagesOwnEnter() throws {
        let rig = Rig(submitDelay: 0.15)
        rig.bus.noteOwnerInput("worker", .text)
        rig.io.screen = MockIO.screen(.claude, holding: "my draft")
        rig.send("one")
        rig.send("two")
        rig.wait(90)
        let sent = rig.recorded("send").compactMap { $0["message_id"] as? String }
        #expect(sent.count == 2)
        #expect(rig.io.typed.isEmpty)
        rig.bus.noteOwnerInput("worker", .submit)
        rig.io.screen = MockIO.emptied(.claude)
        rig.hook("UserPromptSubmit", ["prompt": "my draft"])
        rig.wait(4)
        #expect(rig.io.typed.contains("one") && rig.io.typed.contains("two"))
        rig.fire()
        rig.wait(5)
        #expect(rig.enters == 0)
        #expect(ids(rig, "deliver").isEmpty)
        #expect(ids(rig, "paste") == sent)
        rig.io.screen = MockIO.screen(.claude, holding: rig.io.typed)
        rig.wait(4)
        #expect(rig.enters == 1)
        #expect(ids(rig, "deliver") == sent)
        #expect(ids(rig, "drop").isEmpty)
    }

    @Test(arguments: [true, false]) func closingAccountsForBothPastedAndWaiting(exitFirst: Bool) {
        let rig = Rig(submitDelay: 0.15)
        rig.send("pasted")
        rig.send("waiting")
        let sent = rig.recorded("send").compactMap { $0["message_id"] as? String }
        if exitFirst { rig.bus.setState("worker", .exited) }
        rig.bus.remove("worker")
        rig.fire()
        #expect(sent.count == 2)
        #expect(ids(rig, "drop") == sent)
        #expect(rig.recorded("drop").allSatisfy { $0["why"] != nil })
        #expect(ids(rig, "deliver").isEmpty)
        #expect(rig.enters == 0)
    }

    @Test func ownerClearingAPasteDoesNotDropTheFollowingMessage() {
        let rig = Rig(submitDelay: 0.15)
        rig.send("first")
        rig.send("next")
        let sent = rig.recorded("send").compactMap { $0["message_id"] as? String }
        rig.bus.noteOwnerInput("worker", .clear)
        rig.fire()
        #expect(ids(rig, "drop") == Array(sent.prefix(1)))
        #expect(rig.bus.info("worker")?.queued == 1)
        rig.io.screen = MockIO.emptied(.claude)
        rig.wait(4)
        rig.io.screen = MockIO.screen(.claude, holding: "[from: fable] next")
        rig.fire()
        #expect(ids(rig, "deliver") == Array(sent.suffix(1)))
    }

    @Test(arguments: [true, false]) func aLaterDropTellsEachOpenSenderOnce(close: Bool) throws {
        let rig = Rig(submitDelay: 0.15)
        let a = MockIO(), b = MockIO()
        let first = rig.bus.add(name: "first", kind: .claude, io: a)
        let second = rig.bus.add(name: "second", kind: .claude, io: b)
        rig.bus.setState("first", .idle)
        rig.bus.setState("second", .idle)
        rig.bus.setState("worker", .prompt)
        for token in [first, second, first] {
            _ = rig.bus.handle(path: "/send", token: token, body: body(["pane": "worker", "text": "Bus notice: user text"]))
        }
        rig.bus.setState("worker", .idle)
        if close {
            rig.bus.remove("worker")
        } else {
            rig.clock += 0.01
            rig.bus.noteOwnerInput("worker", .text)
        }
        rig.fire()
        let reason = try #require(rig.recorded("drop").first?["why"] as? String)
        for io in [a, b] {
            #expect(io.typed.contains("worker"))
            #expect(io.typed.contains("not sent"))
            #expect(io.typed.contains(reason))
            #expect(io.typed.components(separatedBy: "Bus notice:").count == 2)
        }
        if !close {
            let count = rig.io.written.count
            rig.bus.remove("first")
            rig.bus.remove("second")
            rig.wait(6)
            #expect(rig.io.written.count == count)
            #expect(rig.bus.info("worker")?.queued == 0)
        }
    }
}
