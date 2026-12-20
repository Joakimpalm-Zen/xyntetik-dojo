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

    @Test func aLongToolRunOccupiesOneEntryAndNeverEchoesArguments() throws {
        var activity = StudioActivity()
        let shell = try #require(StudioEntry(["hook_event_name": "PostToolUse", "tool_name": "Bash",
            "tool_input": ["command": "git status -- private"], "tool_response": "private"], tokens: []))
        for index in 1...150 {
            activity.record(shell)
            #expect(activity.replacing == (index > 1))
        }
        #expect(activity.title == "150 tool calls · Git status")
        #expect(activity.details == "Git status × 150")
        let failed = try #require(StudioEntry(["hook_event_name": "PostToolUseFailure", "tool_name": "Bash",
            "tool_input": ["command": "cargo test private"], "error": "private"], tokens: []))
        activity.record(failed)
        #expect(activity.title.contains("151 tool calls") && activity.title.contains("1 failed"))
        #expect(activity.details.contains("Tests") && !activity.details.contains("private"))
        activity.record(StudioEntry(delivered: "peer", tokens: []))
        activity.record(shell)
        #expect(!activity.replacing && activity.title == "Git status")
        activity.record(try #require(StudioEntry(["hook_event_name": "Stop", "last_assistant_message": "done"], tokens: [])))
        activity.record(shell)
        #expect(!activity.replacing)
    }

    @Test func activityWithoutCommandMetadataIsBoundedAndHonest() throws {
        var activity = StudioActivity()
        for i in 0..<120 {
            let item = try #require(StudioEntry(["hook_event_name": "PostToolUse", "tool_name": "plugin_\(i)"], tokens: []))
            activity.record(item)
        }
        #expect(activity.details.split(separator: "\n").count <= 9)
        activity = StudioActivity()
        let bash = try #require(StudioEntry(["hook_event_name": "PostToolUse", "tool": "bash"], tokens: []))
        activity.record(bash)
        activity.record(bash)
        #expect(activity.title == "2 shell commands")
        #expect(activity.details == "Shell commands × 2")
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

    @Test func piRequiresItsOwnMarkerIncludingExactLineOrUTF16Count() throws {
        let rule = String(repeating: "─", count: 40)
        func screen(_ row: String, _ footer: String = "12% used") -> PaneScreen {
            PaneScreen(lines: [rule, row, rule, "work", footer], cursorLine: 1)
        }
        let editor = try #require(StudioEditor(kind: .pi, screen: screen(""), columns: 40))
        let lines = String(repeating: "a\n", count: 13) + "b"
        let large = String(repeating: "🪴", count: 520)
        #expect(editor.received(lines, screen: screen("[paste #1 +14 lines]"), columns: 40))
        #expect(editor.received(large, screen: screen("[paste #25 1040 chars]"), columns: 40))
        for value in ["[paste #1 +13 lines]", "[paste #a +14 lines]", "[paste # +14 lines]", "[paste #1 +14 lines]x"] {
            #expect(!editor.received(lines, screen: screen(value), columns: 40))
        }
        #expect(!editor.received(lines, screen: screen("[paste #1 +14 lines]", "12% changed"), columns: 40))
        #expect(StudioEditor(kind: .pi, screen: screen("draft"), columns: 40) == nil)
        #expect(StudioEditor(kind: .pi, screen: screen("", "Select"), columns: 40) == nil)
    }

    @Test func theLongDeshiSummaryAlsoWorksForTheOwner() throws {
        let rule = String(repeating: "─", count: 42)
        let text = String(repeating: "line\n", count: 20) + "last"
        let footer = "Deshi · ctx 1k"
        let idle = PaneScreen(lines: [rule, "❯ ", rule, footer], cursorLine: 1)
        let editor = try #require(StudioEditor(kind: .deshi, screen: idle, columns: 44))
        let data = Data(text.utf8)
        let summary = "❯ [paste \(data.count) \(BusRecord.hash(data).prefix(20))]"
        let screen = PaneScreen(lines: [rule, summary, "  line", "  last", rule, footer], cursorLine: 3)
        #expect(editor.received(text, screen: screen, columns: 44))
        #expect(!editor.received("x" + text, screen: screen, columns: 44))
    }

    @Test func aPeerCannotSlipIntoTheOwnerPaste() {
        let peer = MockIO()
        let key = bus.add(name: "peer", kind: .claude, io: peer)
        var pending: (() -> Void)?
        bus.schedule = { _, work in pending = work }
        bus.studioSend("worker", text: "owner") { #expect($0 == .submitted) }
        let request = body(["pane": "worker", "text": "test"])
        #expect(bus.handle(path: "/send", token: key, body: request).status == 200)
        #expect(io.written.count == 1)
        io.screen = ComposerTests.codex("› owner")
        pending?()
        #expect(io.written == [Delivery.bytes("owner", bracketedPaste: true), Delivery.enter])
    }

    @Test func onlyDeliveredPeerTextReachesTheFeed() {
        let peer = MockIO()
        let key = bus.add(name: "peer", kind: .claude, io: peer)
        var text = [String]()
        bus.onStudioEntry = { _, entry in text.append(entry.text) }
        bus.submitDelay = 0
        bus.setState("worker", .prompt)
        let request = body(["pane": "worker", "text": "review " + key])
        #expect(bus.handle(path: "/send", token: key, body: request).status == 200)
        #expect(text.isEmpty)
        bus.setState("worker", .idle)
        #expect(text.count == 1)
        #expect(text.first?.hasPrefix("[from: peer] review") == true)
        #expect(!text.joined().contains(key))
    }

    @Test func aPendingOwnerPasteBlocksRunnerReplacement() {
        let client = MockIO(kind: .pi)
        client.bracketedPasteEnabled = true
        client.snapshot = PaneScreen(lines: ["─────────", "", "─────────", "10% used"], cursorLine: 1)
        _ = bus.add(name: "local", kind: .pi, io: client)
        bus.setSession("local", "sample")
        bus.setState("local", .idle)
        bus.schedule = { _, _ in }
        bus.studioSend("local", text: "test") { _ in }
        #expect(client.written.count == 1)
        let changed = bus.beginRunnerChange("local", session: "sample")
        #expect(!changed)
    }
}
