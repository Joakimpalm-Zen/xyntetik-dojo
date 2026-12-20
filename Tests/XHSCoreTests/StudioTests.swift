import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct StudioTests {
    let bus = Bus()
    let io = MockIO(kind: .codex)
    let token: String
    init() {
        token = bus.add(name: "worker", kind: .codex, io: io)
        io.bracketedPasteEnabled = true
        io.screen = ComposerTests.codex("› Ask Codex to do anything")
        bus.setState("worker", .idle)
    }

    @Test func ownerTextGoesOnlyToTheChosenPaneAfterEcho() {
        var next: (() -> Void)?
        bus.schedule = { _, work in next = work }
        let text = "one\ntwo"
        var sent = false
        bus.studioSend("worker", text: text) { sent = $0 == .submitted }
        #expect(io.written == [Delivery.bytes(text, bracketedPaste: true)])
        bus.studioSend("worker", text: "again") { #expect($0 != .submitted) }
        #expect(io.written.count == 1)
        io.screen = ComposerTests.codex("› one\n  two")
        next?()
        #expect(sent)
        #expect(io.written.last == Delivery.enter)
        #expect(bus.info("worker")?.state == .running)
    }

    @Test func aPromptOrDraftNeverReceivesStudioInput() {
        for state in [PaneState.prompt, .starting, .running, .exited] {
            bus.setState("worker", state)
            bus.studioSend("worker", text: "y") { #expect($0 != .submitted) }
        }
        #expect(io.written.isEmpty)
    }

    @Test func badInputAndOccupiedEditorsStayUntouched() {
        for text in ["  \n", "a\u{1b}[201~b", "a\0b", String(repeating: "a", count: 65537)] {
            bus.studioSend("worker", text: text) { #expect($0 != .submitted) }
        }
        io.bracketedPasteEnabled = false
        bus.studioSend("worker", text: "hi") { #expect($0 != .submitted) }
        io.bracketedPasteEnabled = true
        io.screen = ComposerTests.codex("› unfinished")
        bus.studioSend("worker", text: "hi") { #expect($0 != .submitted) }
        io.screen = "Allow?\n› Yes\n  enter select"
        bus.studioSend("worker", text: "y") { #expect($0 != .submitted) }
        #expect(io.written.isEmpty)
    }

    @Test(arguments: ["prompt", "owner", "switch", "replace", "mismatch", "exit", "alternate"])
    func aRaceBetweenPasteAndEnterHoldsTheEnter(_ change: String) {
        var callbacks = [() -> Void]()
        bus.schedule = { _, work in callbacks.append(work) }
        bus.studioSend("worker", text: "yes") { #expect($0 != .submitted) }
        #expect(io.written.count == 1)
        io.screen = ComposerTests.codex("› yes")
        switch change {
        case "prompt":
            bus.setState("worker", .prompt)
            bus.setState("worker", .idle)
        case "owner": bus.noteOwnerInput("worker", .other)
        case "switch": bus.cancelStudioSend("worker")
        case "replace":
            bus.remove("worker")
            _ = bus.add(name: "worker", kind: .codex, io: io)
        case "mismatch": io.screen = ComposerTests.codex("› changed")
        case "exit": bus.setState("worker", .exited)
        default: io.alternate = true
        }
        for _ in 0..<24 where !callbacks.isEmpty { callbacks.removeFirst()() }
        #expect(io.written.count == 1)
    }

    @Test func studioOnlyShowsFinalRepliesAndToolNames() throws {
        var entries = [String]()
        bus.onStudioEntry = { name, entry in
            #expect(name == "worker")
            entries.append(entry.text)
        }
        for args in [
            ["hook_event_name":"PostToolUse", "tool_name":"Read", "tool_input":"hidden"],
            ["hook_event_name":"PermissionRequest", "last_assistant_message":"private"],
            ["hook_event_name":"Stop", "last_assistant_message":"Done " + token, "reasoning":"private"]
        ] {
            let data = try JSONSerialization.data(withJSONObject: args)
            _ = bus.handle(path: "/hook", token: token, body: data)
        }
        #expect(entries.count == 2)
        #expect(entries.first == "Read")
        #expect(entries.last?.hasPrefix("Done") == true)
        #expect(!entries.joined().contains(token))
    }

    @Test func aLateSessionStartCannotReleaseQueuedOwnerInput() {
        var completions = 0
        bus.onStudioTurnEnded = { _ in completions += 1 }
        for event in ["SessionStart", "UserPromptSubmit", "Notification", "PostToolUse"] {
            _ = bus.handle(path: "/hook", token: token, body: body(["hook_event_name":event, "notification_type":"idle_prompt"]))
        }
        bus.setState("worker", .idle)
        #expect(completions == 0)
        _ = bus.handle(path: "/hook", token: token, body: body(["hook_event_name":"Stop"]))
        #expect(completions == 1)
    }
}
