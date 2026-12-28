import Foundation
import Testing
@testable import XHSCore

@MainActor
@Suite struct BusTests {
    let bus = Bus()
    let senderIO = MockIO()
    let targetIO = MockIO(kind: .codex)
    let senderToken: String
    let targetToken: String

    init() {
        bus.submitDelay = 0
        senderToken = bus.add(name: "claude-1", kind: .claude, io: senderIO)
        targetToken = bus.add(name: "codex-1", kind: .codex, host: "box", io: targetIO)
    }

    func call(_ op: String, _ args: [String: Any] = [:], token: String? = nil) -> (Int, [String: Any]) {
        let r = bus.handle(path: "/" + op, token: token ?? senderToken, body: body(args))
        return (r.status, json(r.body))
    }

    /// Whether a key marks text in the composer, whatever else the case carries.
    func isText(_ key: Bus.OwnerKey) -> Bool {
        if case .text = key { return true }
        return false
    }

    func hook(_ token: String, _ event: String, _ extra: [String: Any] = [:]) {
        var args = extra
        args["hook_event_name"] = event
        let r = bus.handle(path: "/hook", token: token, body: body(args))
        #expect(r.status == 200)
        #expect(r.body.isEmpty)
    }

    @Test func requestsNeedAKnownToken() {
        #expect(bus.handle(path: "/panes", token: nil, body: Data()).status == 401)
        #expect(bus.handle(path: "/panes", token: "nope", body: Data()).status == 401)
        #expect(call("bogus").0 == 404)
        #expect(bus.handle(path: "/send", token: senderToken, body: Data("[1]".utf8)).status == 400)
    }

    @Test func panesListsEveryPaneAndTheCaller() {
        let (status, result) = call("panes")
        #expect(status == 200)
        #expect(result["you"] as? String == "claude-1")
        let panes = result["panes"] as? [[String: Any]] ?? []
        #expect(panes.map { $0["name"] as? String } == ["claude-1", "codex-1"])
        #expect(panes[1]["host"] as? String == "box")
        #expect(panes[1]["state"] as? String == "starting")
    }

    @Test func sendToIdlePaneTypesPrefixedLineAndEnter() {
        hook(targetToken, "SessionStart")
        let (status, result) = call("send", ["pane": "codex-1", "text": "please review"])
        #expect(status == 200)
        #expect(result["delivered"] as? Bool == true)
        #expect(targetIO.typed == "[from: claude-1] please review\r")
        #expect(targetIO.written.last == Delivery.enter)
        #expect(bus.info("codex-1")?.state == .running)
    }

    @Test func neverTypesIntoAPromptQueuesUntilIdle() {
        hook(targetToken, "SessionStart")
        hook(targetToken, "UserPromptSubmit")
        hook(targetToken, "PermissionRequest")
        let (status, result) = call("send", ["pane": "codex-1", "text": "yes"])
        #expect(status == 200)
        #expect(result["delivered"] as? Bool == false)
        #expect(result["state"] as? String == "prompt")
        #expect(result["queued"] as? Int == 1)
        #expect((result["note"] as? String)?.contains("never types into a prompt") == true)
        #expect(targetIO.written.isEmpty)
        bus.tick()
        #expect(targetIO.written.isEmpty)
        hook(targetToken, "PostToolUse")
        #expect(targetIO.typed == "[from: claude-1] yes\r")
        #expect(bus.info("codex-1")?.queued == 0)
        hook(targetToken, "Notification", ["notification_type": "permission_prompt"])
        _ = call("send", ["pane": "codex-1", "text": "again"])
        bus.tick()
        #expect(targetIO.typed == "[from: claude-1] yes\r")
        hook(targetToken, "Stop")
        #expect(targetIO.typed == "[from: claude-1] yes\r[from: claude-1] again\r")
    }

    @Test func startingPaneQueuesUntilSessionStart() {
        _ = call("send", ["pane": "codex-1", "text": "hello"])
        #expect(targetIO.written.isEmpty)
        hook(targetToken, "SessionStart")
        #expect(targetIO.typed == "[from: claude-1] hello\r")
    }

    @Test func runningPaneGetsTheMessageIntoItsOwnInput() {
        hook(targetToken, "UserPromptSubmit")
        let (_, result) = call("send", ["pane": "codex-1", "text": "later"])
        #expect(result["delivered"] as? Bool == true)
        #expect(result["state"] as? String == "running")
        #expect((result["note"] as? String)?.contains("busy") == true)
        #expect(targetIO.typed == "[from: claude-1] later\r")
        #expect(bus.info("codex-1")?.state == .running)
    }

    @Test func theWholeQueueGoesAsOneInput() {
        hook(targetToken, "SessionStart")
        hook(targetToken, "UserPromptSubmit")
        bus.noteOwnerInput("codex-1")
        targetIO.bracketedPasteEnabled = true
        _ = call("send", ["pane": "codex-1", "text": "one"])
        _ = call("send", ["pane": "codex-1", "text": "two"])
        #expect(bus.info("codex-1")?.queued == 2)
        bus.noteOwnerInput("codex-1", .clear)
        hook(targetToken, "Stop")
        #expect(targetIO.written.isEmpty)
        bus.now = { Date().addingTimeInterval(10) }
        bus.tick()
        #expect(targetIO.typed.hasSuffix("[from: claude-1] one\n[from: claude-1] two\u{1b}[201~\r"))
        #expect(bus.info("codex-1")?.queued == 0)
    }

    /// D18, 2026-11-09: the owner submitted a prompt, Codex refused the turn at its usage limit before any
    /// submit hook, and the text left the composer. The hold stayed, and a message sat queued for good.
    @Test func aTurnRefusedBeforeItsHookEndsTheHoldOnceTheComposerShowsEmpty() {
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        targetIO.screen = ComposerTests.codex("› resume the review")
        for _ in 0..<5 { bus.noteOwnerInput("codex-1", .text) }
        bus.noteOwnerInput("codex-1", .submit)
        // No hook: the turn was refused. The screen still shows the draft for a moment.
        let (_, result) = call("send", ["pane": "codex-1", "text": "your turn"])
        #expect(result["delivered"] as? Bool == false)
        #expect((result["note"] as? String)?.contains("composer shows empty") == true)
        clock += 60
        bus.tick()
        #expect(targetIO.written.isEmpty, "the draft is still on the screen")
        #expect(bus.info("codex-1")?.draft == true)
        // The harness took the text out of the composer and said it is at its limit.
        targetIO.screen = ComposerTests.codex("› Ask Codex to do anything")
            .replacingOccurrences(of: "• Working (3m 24s • esc to interrupt)", with: "■ You've hit your usage limit.")
        clock += 1
        bus.tick()
        #expect(targetIO.typed == "[from: claude-1] your turn\r")
        #expect(bus.info("codex-1")?.draft == false)
        #expect(bus.info("codex-1")?.queued == 0)
    }

    @Test func anEmptyLookingComposerWaitsForTheOwnerToStopTyping() {
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        // A key the harness has not drawn yet: the screen still shows the placeholder.
        targetIO.screen = ComposerTests.codex("› Ask Codex to do anything")
        bus.noteOwnerInput("codex-1", .text)
        _ = call("send", ["pane": "codex-1", "text": "wait"])
        clock += 1
        bus.tick()
        #expect(targetIO.written.isEmpty)
        #expect(bus.info("codex-1")?.draft == true)
    }

    @Test func unsentOwnerTextHoldsTheQueueUntilItIsSentOrCleared() {
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        bus.noteOwnerInput("codex-1", .text)
        bus.noteOwnerInput("codex-1", .text)
        let (_, result) = call("send", ["pane": "codex-1", "text": "wait"])
        #expect(result["delivered"] as? Bool == false)
        #expect((result["note"] as? String)?.contains("unsent text") == true)
        #expect(bus.info("codex-1")?.draft == true)
        clock += 60
        bus.tick()
        #expect(targetIO.written.isEmpty)
        for _ in 0..<5 { bus.noteOwnerInput("codex-1", .other) }
        clock += 60
        bus.tick()
        #expect(targetIO.written.isEmpty, "deleting never proves the composer empty")
        #expect(bus.info("codex-1")?.draft == true)
        bus.noteOwnerInput("codex-1", .clear)
        #expect(bus.info("codex-1")?.draft == false)
        clock += 60
        bus.tick()
        #expect(targetIO.typed == "[from: claude-1] wait\r")
        bus.noteOwnerInput("codex-1", .text)
        bus.noteOwnerInput("codex-1", .clear)
        #expect(bus.info("codex-1")?.draft == false)
    }

    @Test func holdsWhileTheOwnerTypes() {
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        bus.noteOwnerInput("codex-1", .other)
        let (_, result) = call("send", ["pane": "codex-1", "text": "wait"])
        #expect(result["delivered"] as? Bool == false)
        clock += 1
        bus.tick()
        #expect(targetIO.written.isEmpty)
        clock += 3
        bus.tick()
        #expect(targetIO.typed == "[from: claude-1] wait\r")
    }

    @Test func bracketedPasteKeepsLinesTogether() {
        targetIO.bracketedPasteEnabled = true
        hook(targetToken, "SessionStart")
        _ = call("send", ["pane": "codex-1", "text": "line 1\nline 2"])
        #expect(targetIO.typed == "\u{1b}[200~[from: claude-1] line 1\nline 2\u{1b}[201~\r")
    }

    @Test func controlSequencesCannotBreakOutOfTheMessage() {
        targetIO.bracketedPasteEnabled = true
        hook(targetToken, "SessionStart")
        _ = call("send", ["pane": "codex-1", "text": "a\u{1b}[201~\ry\u{1b}[200~"])
        #expect(targetIO.typed == "\u{1b}[200~[from: claude-1] a[201~\ny[200~\u{1b}[201~\r")
    }

    @Test func sendErrors() {
        #expect(call("send", ["pane": "nobody", "text": "x"]).0 == 404)
        #expect(call("send", ["text": "x"]).0 == 404)
        #expect(call("send", ["pane": "codex-1", "text": " \u{1b} "]).0 == 400)
        #expect(call("send", ["pane": "codex-1", "text": String(repeating: "x", count: Bus.maxMessageLength + 1)]).0 == 413)
        bus.setState("codex-1", .exited)
        #expect(call("send", ["pane": "codex-1", "text": "x"]).0 == 409)
    }

    @Test func unicodeTagsAreRemovedBeforeSendingRecordingOrReading() {
        let hidden = String(String.UnicodeScalarView((0xE0000...0xE007F).compactMap(Unicode.Scalar.init)))
        let visible = "test 👩‍💻 ✈️ café سلام"
        let rig = PromptHookLostTests.Rig()
        rig.send("test" + hidden + " 👩‍💻 ✈️ café سلام")
        #expect(rig.io.typed == "[from: fable] " + visible + "\r")
        #expect(rig.recorded("send").last?["text"] as? String == visible)
        #expect(call("send", ["pane": "codex-1", "text": hidden]).0 == 400)

        let original = "one" + hidden + "\n  " + visible
        targetIO.screen = original
        #expect(call("read", ["pane": "codex-1"]).1["text"] as? String == "one\n  " + visible)
        #expect(targetIO.screen == original)
    }

    @Test func unicodeTagsCannotTurnAnOrdinaryMessageIntoACommand() {
        hook(targetToken, "SessionStart")
        #expect(call("send", ["pane": "codex-1", "text": "/com\u{E0041}pact"]).0 == 200)
        #expect(targetIO.typed == "[from: claude-1] /compact\r")
    }

    @Test func readReturnsTheLastLines() {
        targetIO.screen = "one\ntwo  \nthree\n\n   \n"
        let (status, result) = call("read", ["pane": "codex-1", "lines": 2])
        #expect(status == 200)
        #expect(result["text"] as? String == "two\nthree")
        #expect(call("read", ["pane": "codex-1"]).1["text"] as? String == "one\ntwo\nthree")
        #expect(call("read", ["pane": "codex-1", "lines": 0]).1["text"] as? String == "three")
    }

    @Test func modelSwitchUpdatesTheHeader() {
        hook(targetToken, "SessionStart", ["model": "claude-opus-5-5"])
        #expect(bus.info("codex-1")?.model == "claude-opus-5-5")
        hook(targetToken, "PostModelSwitch", ["from_model": "claude-opus-5-5", "to_model": "claude-sonnet-5-5"])
        #expect(bus.info("codex-1")?.model == "claude-sonnet-5-5")
        #expect(bus.info("codex-1")?.state == .idle)
    }

    /// D29: a resume names no model in its SessionStart; a Claude pane on this Mac reads it from the transcript.
    @Test func aResumedClaudePaneTakesItsModelFromTheTranscript() throws {
        bus.transcriptRoot = fixtureDirectory
        let url = fixtureDirectory.appendingPathComponent("resumed-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(#"{"type":"assistant","message":{"model":"claude-fable-5-2","content":[]}}"#.utf8).write(to: url)
        hook(senderToken, "SessionStart", ["source": "resume", "transcript_path": url.path])
        #expect(bus.info("claude-1")?.model == "claude-fable-5-2")
        // A pane on a host has its transcript there: nothing is read here.
        hook(targetToken, "SessionStart", ["source": "resume", "transcript_path": url.path])
        #expect(bus.info("codex-1")?.model == "")
        // A model the hook names wins over the transcript.
        hook(senderToken, "SessionStart", ["source": "startup", "model": "claude-opus-5-5", "transcript_path": url.path])
        #expect(bus.info("claude-1")?.model == "claude-opus-5-5")
    }

    @Test func stateReportsQueueAndModel() {
        hook(targetToken, "SessionStart", ["model": "gpt-x"])
        hook(targetToken, "PermissionRequest")
        _ = call("send", ["pane": "codex-1", "text": "q"])
        let (_, result) = call("state", ["pane": "codex-1"])
        #expect(result["state"] as? String == "prompt")
        #expect(result["queued"] as? Int == 1)
        #expect(result["draft"] as? Bool == false)
        #expect(result["model"] as? String == "gpt-x")
        #expect(result["kind"] as? String == "codex")
    }

    @Test func idleNotificationReleasesAPaneLeftAtPrompt() {
        hook(targetToken, "PermissionRequest")
        _ = call("send", ["pane": "codex-1", "text": "after"])
        #expect(targetIO.written.isEmpty)
        hook(targetToken, "Notification", ["notification_type": "idle_prompt"])
        #expect(targetIO.typed == "[from: claude-1] after\r")
    }

    @Test func runningPaneWithAStillScreenIsIdleAgain() {
        // A turn that ends without a Stop hook (usage limit, lost hook) must not hold messages forever.
        var clock = Date(timeIntervalSince1970: 1_000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        hook(targetToken, "UserPromptSubmit")
        targetIO.screen = ComposerTests.codex("› resume the review").replacingOccurrences(of: "3m 24s", with: "1s")
        bus.noteOwnerInput("codex-1", .text)
        call("send", ["pane": "codex-1", "text": "hi"])
        #expect(bus.info("codex-1")?.state == .running)
        #expect(targetIO.written.isEmpty)
        bus.noteOwnerInput("codex-1", .clear)
        for s in 1...14 {
            clock = clock.addingTimeInterval(1)
            if s < 6 { targetIO.screen = ComposerTests.codex("› resume the review").replacingOccurrences(of: "3m 24s", with: "\(s)s") }
            bus.tick()
            #expect(bus.info("codex-1")?.state == .running, "second \(s)")
        }
        // 5 seconds of change, then still: idle after 15 quiet seconds, not before.
        for _ in 15...19 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("codex-1")?.state == .running)
        clock = clock.addingTimeInterval(1); bus.tick()
        // second 20: the screen has been still for 15 seconds since its last change at second 5 (D39: this
        // took either state, so a rule a second later or sooner passed it)
        #expect(bus.info("codex-1")?.state == .idle)
        clock = clock.addingTimeInterval(1); bus.tick()
        #expect(targetIO.typed.contains("[from: claude-1] hi"))
        #expect(bus.info("codex-1")?.queued == 0)
    }

    @Test func aFreshCodexPaneIsIdleOnceItsComposerIsOnScreen() {
        var clock = Date(timeIntervalSince1970: 1_000)
        bus.now = { clock }
        call("send", ["pane": "codex-1", "text": "hi"])
        #expect(bus.info("codex-1")?.state == .starting)
        targetIO.screen = ">_ OpenAI Codex (v0.165.0)\nloading"
        for _ in 1...5 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("codex-1")?.state == .starting)
        // as Codex draws it: an empty row under the composer, and its hint row set in
        targetIO.screen = ">_ OpenAI Codex (v0.165.0)\n\n› Ask Codex to do anything\n\n  ? for shortcuts"
        for _ in 1...2 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("codex-1")?.state == .starting)
        for _ in 1...3 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(targetIO.typed.contains("[from: claude-1] hi"))
        // A Claude pane has no fingerprint: it announces its own session start.
        let claudeIO = MockIO()
        bus.add(name: "claude-2", kind: .claude, io: claudeIO)
        claudeIO.screen = "Ask Codex to do anything"
        for _ in 1...10 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("claude-2")?.state == .starting)
    }

    @Test func hooksRestartTheQuietClockAndPromptIsNeverTimedOut() {
        var clock = Date(timeIntervalSince1970: 1_000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        hook(targetToken, "UserPromptSubmit")
        targetIO.screen = "still"
        for _ in 1...10 { clock = clock.addingTimeInterval(1); bus.tick() }
        hook(targetToken, "PostToolUse")
        for _ in 1...10 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("codex-1")?.state == .running)
        hook(targetToken, "PermissionRequest")
        for _ in 1...60 { clock = clock.addingTimeInterval(1); bus.tick() }
        #expect(bus.info("codex-1")?.state == .prompt)
    }

    @Test func renamedPaneKeepsItsTokenAndQueueAndCarriesTheNewName() {
        hook(senderToken, "SessionStart")
        hook(targetToken, "SessionStart")
        hook(targetToken, "PermissionRequest")
        #expect(call("send", ["pane": "codex-1", "text": "later"]).0 == 200)
        #expect(bus.rename("codex-1", to: "builder") == nil)
        #expect(bus.names == ["claude-1", "builder"])
        #expect(call("send", ["pane": "codex-1", "text": "x"]).0 == 404)
        #expect(bus.info("builder")?.queued == 1)
        hook(targetToken, "Stop")
        #expect(targetIO.typed == "[from: claude-1] later\r")
        #expect(call("send", ["pane": "claude-1", "text": "hi"], token: targetToken).0 == 200)
        #expect(senderIO.typed == "[from: builder] hi\r")
        #expect(bus.rename("builder", to: "Builder") == PaneNames.rule)
        #expect(bus.rename("builder", to: "claude-1") == "claude-1 is already open.")
        #expect(bus.rename("builder", to: "builder") == nil)
        #expect(bus.rename("codex-1", to: "other") == "no pane named 'codex-1'")
    }

    @Test func aRunnerPaneRunsOnceItListensAndTakesNoMessages() {
        var clock = Date(timeIntervalSince1970: 1_000)
        bus.now = { clock }
        let io = MockIO()
        bus.add(name: "runner-1", kind: .runner, io: io)
        #expect(call("send", ["pane": "runner-1", "text": "hi"]).0 == 409)
        io.screen = "Downloading Runner ..."
        for _ in 0..<5 { clock += 1; bus.tick() }
        #expect(bus.info("runner-1")?.state == .starting)
        #expect(bus.info("runner-1")?.model == "")
        io.screen = "Serving ibm-granite/granite-4.1-3b-GGUF:Q4_K_M -c 8192 --kv fp4 --mlock\nhf: fetching ..."
        clock += 1; bus.tick()
        #expect(bus.info("runner-1")?.state == .starting)
        #expect(bus.info("runner-1")?.model == "fetching granite-4.1-3b-GGUF:Q4_K_M")
        io.screen = "server listening on http://127.0.0.1:8080 — 1 slot sharing 8 threads"
        for _ in 0..<5 { clock += 1; bus.tick() }
        #expect(bus.info("runner-1")?.state == .running)
        for _ in 0..<40 { clock += 1; bus.tick() }
        #expect(bus.info("runner-1")?.state == .running)
        #expect(call("send", ["pane": "runner-1", "text": "hi"]).0 == 409)
        #expect(io.written.isEmpty)
    }

    @Test func keysAreClassifiedFromTheBytesTheTerminalSends() {
        let text = ["a", "p\u{e5}", "\t", "\n", "\u{19}", "\u{1b}[200~hello world\u{1b}[201~",
                    "\u{1b}[97u", "\u{1b}[13;2u", "\u{1b}[106;5u", "\u{1b}[122;5u", "\u{1b}[97;1:2u", "\u{1b}a", "\u{1b}[57400u"]
        let history = ["\u{1b}[A", "\u{1b}[B", "\u{1b}[1;2B", "\u{1b}OA", "\u{1b}OB"]
        let submit = ["\r", "\u{1b}[13u"]
        let clear = ["\u{3}", "\u{1b}[99;5u"]
        let other = ["\u{7f}", "\u{8}", "\u{1b}", "\u{1b}[C", "\u{1b}[D", "\u{1b}[H", "\u{1b}[F", "\u{1b}[3~", "\u{1b}[5~", "\u{1b}[1;5D",
                     "\u{1b}OD", "\u{1b}[127u", "\u{1b}[127;1:3u", "\u{1b}[57364u", "\u{1b}[<0;10;5M"]
        let reply = ["\u{1b}[24;80R", "\u{1b}[?62;c", "\u{1b}[0n", "\u{1b}]11;rgb:f3f3/efef/e6e6\u{1b}\\", "\u{1b}[?1u", "\u{1b}[I", "\u{1b}P1$r\u{1b}\\"]
        for (keys, expected) in [(text, Bus.OwnerKey.text), (history, .history), (submit, .submit), (clear, .clear), (other, .other), (reply, .reply)] {
            for k in keys { #expect(OwnerInput.key(Array(k.utf8)[...]) == expected, Comment(rawValue: k.debugDescription)) }
        }
    }

    @Test func theHoldStaysUntilEnterOrCtrlCConfirmsTheComposerIsEmpty() {
        // A terminal cannot tell the app that the composer is empty: Home and three Backspaces leave
        // "abc" in pi; undo and yank bring text back; a tab pastes as several spaces; Ctrl-J in its
        // kitty encoding is a newline. Only Enter and Ctrl-C are confirmations.
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        for key in ["a", "b", "c"] { bus.noteOwnerInput("codex-1", OwnerInput.key(Array(key.utf8)[...])) }
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("\u{1b}[H".utf8)[...]))   // Home
        for _ in 0..<3 { bus.noteOwnerInput("codex-1", OwnerInput.key([0x7F])) }
        _ = call("send", ["pane": "codex-1", "text": "wait"])
        clock += 60; bus.tick()
        #expect(targetIO.written.isEmpty, "Backspaces at the start of the line deleted nothing")
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x03]))
        clock += 60; bus.tick()
        #expect(targetIO.typed == "[from: claude-1] wait\r")
        targetIO.written = []
        hook(targetToken, "Stop")
        // Ctrl-J in the kitty encoding, then one Backspace: the "a" before it is still there.
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("a".utf8)[...]))
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("\u{1b}[106;5u".utf8)[...]))
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x7F]))
        _ = call("send", ["pane": "codex-1", "text": "two"])
        clock += 60; bus.tick()
        #expect(targetIO.written.isEmpty, "a newline typed as kitty Ctrl-J is text")
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x0D]))
        targetIO.screen = MockIO.emptied(.codex)   // with its composer empty (D39: the hook alone is not enough)
        hook(targetToken, "UserPromptSubmit")   // the harness confirms the submission
        clock += 60; bus.tick()
        #expect(targetIO.typed == "[from: claude-1] two\r")
        targetIO.written = []
        hook(targetToken, "Stop")
        // A pasted tab becomes several spaces: two Backspaces leave text, which the composer shows.
        targetIO.screen = MockIO.screen(.codex, holding: "a  ")
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("\u{1b}[200~a\tb\u{1b}[201~".utf8)[...]))
        for _ in 0..<2 { bus.noteOwnerInput("codex-1", OwnerInput.key([0x7F])) }
        _ = call("send", ["pane": "codex-1", "text": "three"])
        clock += 60; bus.tick()
        #expect(targetIO.written.isEmpty, "a pasted tab is not one character")
        // Editing keys that may bring text back (undo, yank) keep the hold; a key release changes nothing.
        #expect(isText(OwnerInput.key(Array("\u{1b}[122;5u".utf8)[...])), "Ctrl-Z")
        #expect(isText(OwnerInput.key(Array("\u{1b}[121;5u".utf8)[...])), "Ctrl-Y")
        #expect(isText(OwnerInput.key([0x19])), "raw Ctrl-Y")
        #expect(OwnerInput.key(Array("\u{1b}[127;1:3u".utf8)[...]) == .other)
        #expect(OwnerInput.key(Array("\u{1b}[D".utf8)[...]) == .other, "Left moves only")
    }

    @Test func enterIsNotASubmissionUntilTheHarnessSaysSo() {
        // In pi, Enter can accept a filename completion and leave the text unsent. The harness's own
        // UserPromptSubmit hook is the proof of a submission; a shell pane has no hooks, so Enter is it there.
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("foo".utf8)[...]))
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x0D]))
        #expect(bus.info("codex-1")?.draft == true, "Enter accepted a completion; nothing was submitted")
        _ = call("send", ["pane": "codex-1", "text": "wait"])
        clock += 60; bus.tick()
        #expect(targetIO.written.isEmpty)
        targetIO.screen = MockIO.emptied(.codex)   // and its composer is empty (D39: the hook alone is not enough)
        hook(targetToken, "UserPromptSubmit")
        #expect(bus.info("codex-1")?.draft == false, "the harness reported the prompt submitted")
        hook(targetToken, "Stop")
        clock += 60; bus.tick()
        #expect(targetIO.typed == "[from: claude-1] wait\r")
        let shellIO = MockIO()
        bus.add(name: "shell-1", kind: .shell, io: shellIO)
        bus.noteOwnerInput("shell-1", OwnerInput.key(Array("ls".utf8)[...]))
        bus.noteOwnerInput("shell-1", OwnerInput.key([0x0D]))
        #expect(bus.info("shell-1")?.draft == false, "a shell has no hooks: Enter is the submission")
        for reply in ["\u{1b}[8;24;80t", "\u{1b}[?2004;1$y", "\u{1b}[3;0;0t"] {
            #expect(OwnerInput.key(Array(reply.utf8)[...]) == .reply, Comment(rawValue: reply.debugDescription))
        }
    }

    @Test func aLateSubmissionHookDoesNotUncoverANewerDraft() {
        // Submit A, start typing B, then A's hook arrives: B is still unsent. A hook only ends the hold
        // when nothing was typed after the last Enter. pi's slash commands and ! bash lines empty the
        // editor without a model turn: the extension reports those as UserInputSubmitted.
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("A".utf8)[...]))
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x0D]))
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("B".utf8)[...]))
        hook(targetToken, "UserPromptSubmit")   // A's hook, late
        #expect(bus.info("codex-1")?.draft == true, "B is still in the composer")
        _ = call("send", ["pane": "codex-1", "text": "wait"])
        clock += 60; bus.tick()
        #expect(targetIO.written.isEmpty)
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x0D]))
        targetIO.screen = MockIO.emptied(.codex)   // Codex took B: its composer is empty (D39: the hook alone is not enough)
        hook(targetToken, "UserPromptSubmit")   // B's hook
        #expect(bus.info("codex-1")?.draft == false)
        hook(targetToken, "Stop")
        clock += 60; bus.tick()
        #expect(targetIO.typed == "[from: claude-1] wait\r")
        targetIO.written = []
        // A slash command: Enter, then the extension's UserInputSubmitted, no turn.
        bus.noteOwnerInput("codex-1", OwnerInput.key(Array("/session".utf8)[...]))
        bus.noteOwnerInput("codex-1", OwnerInput.key([0x0D]))
        let before = bus.info("codex-1")?.state
        hook(targetToken, "UserInputSubmitted")
        #expect(bus.info("codex-1")?.draft == false, "the editor was emptied by a local command")
        #expect(bus.info("codex-1")?.state == before, "a local command is not a model turn")
    }

    @Test func piAgentStartDoesNotClearANewerCompletionDraft() {
        let io = MockIO()
        let token = bus.add(name: "pi-1", kind: .pi, io: io)
        hook(token, "SessionStart")
        bus.noteOwnerInput("pi-1", .text)
        bus.noteOwnerInput("pi-1", .submit)
        hook(token, "UserInputSubmitted")
        #expect(bus.info("pi-1")?.draft == false)
        bus.noteOwnerInput("pi-1", .text)
        bus.noteOwnerInput("pi-1", .submit) // accepts a completion; no editor submission
        hook(token, "UserPromptSubmit") // the earlier prompt finally starts its agent turn
        #expect(bus.info("pi-1")?.draft == true)
        bus.now = { Date().addingTimeInterval(60) }
        _ = call("send", ["pane": "pi-1", "text": "wait"])
        bus.tick()
        #expect(io.written.isEmpty)
    }

    @Test func theTerminalsOwnRepliesNeitherHoldNorCancelAnything() {
        var fire: (() -> Void)?
        bus.schedule = { _, work in fire = work }
        bus.submitDelay = 0.15
        var clock = Date(timeIntervalSince1970: 1000)
        bus.now = { clock }
        hook(targetToken, "SessionStart")
        _ = call("send", ["pane": "codex-1", "text": "one"])
        clock += 0.1
        bus.noteOwnerInput("codex-1", .reply)   // a cursor-position answer during the delay
        fire?()
        #expect(targetIO.typed == "[from: claude-1] one\r")
        #expect(bus.info("codex-1")?.draft == false)
    }

    @Test func enterWaitsForTheDelayAndIsDroppedIfAPromptOpensMeanwhile() {
        var fire: (() -> Void)?
        var clock = Date(timeIntervalSince1970: 1_000)
        bus.now = { clock }
        bus.schedule = { _, work in fire = work }
        bus.submitDelay = 0.15
        hook(targetToken, "SessionStart")
        _ = call("send", ["pane": "codex-1", "text": "one"])
        #expect(targetIO.typed == "[from: claude-1] one")
        // A second send before Enter waits for it instead of landing on the same line.
        _ = call("send", ["pane": "codex-1", "text": "two"])
        #expect(targetIO.typed == "[from: claude-1] one")
        #expect(bus.info("codex-1")?.queued == 1)
        fire?()
        // and then for a look of the screen after that Enter, not the same turn (the second read of #116)
        #expect(targetIO.typed == "[from: claude-1] one\r")
        clock += 1; bus.tick()
        #expect(targetIO.typed == "[from: claude-1] one\r[from: claude-1] two")
        fire?()
        #expect(targetIO.typed == "[from: claude-1] one\r[from: claude-1] two\r")
        clock += 1
        // A prompt that opens between the paste and its Enter: no Enter.
        hook(targetToken, "Stop")
        _ = call("send", ["pane": "codex-1", "text": "three"])
        hook(targetToken, "PermissionRequest")
        fire?()
        #expect(targetIO.typed == "[from: claude-1] one\r[from: claude-1] two\r[from: claude-1] three")
    }

    @Test func aQueuedMessageNamesItsSenderAsOfDelivery() {
        hook(targetToken, "PermissionRequest")
        _ = call("send", ["pane": "codex-1", "text": "later"])
        #expect(bus.rename("claude-1", to: "builder") == nil)
        hook(targetToken, "Stop")
        #expect(targetIO.typed == "[from: builder] later\r")
    }

    @Test func removedPaneIsGone() {
        bus.remove("codex-1")
        #expect(bus.names == ["claude-1"])
        #expect(bus.handle(path: "/panes", token: targetToken, body: Data()).status == 401)
    }

    @Test func tokensAreUniqueAndLong() {
        let a = Bus.newToken(), b = Bus.newToken()
        #expect(a != b)
        #expect(a.count == 48)
    }
}
