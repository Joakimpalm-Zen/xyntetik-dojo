import Foundation
import Testing
@testable import XHSCore

/// The suite's own programs against a real bus, as processes: what one of them sends, another must
/// take. The bus needs no window for this. `Bus` and `BusServer` are the same code the desktop app runs,
/// served here on a free port of this machine with two panes that have a token each.
///
/// The programs come in by the environment and from nowhere else:
///
///     DOJO_CONTRACT_BOCKA=/path/to/a/built/bocka swift test --filter ContractTests
///
/// Without it the test says that it skipped and passes, so that the core's tests run anywhere. With
/// `DOJO_CONTRACT_REQUIRED=1`, as the contracts job sets it, a missing program is a failure: a build
/// that did not happen must never look like a contract that held.
@MainActor
@Suite struct ContractTests {
    private static let environment = ProcessInfo.processInfo.environment

    /// Waits for something the bus does a moment after it has answered, such as typing into a pane.
    private func eventually(_ what: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if what() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return what()
    }

    /// A program that does not end is stopped at the limit and its check fails; the run does not hang.
    /// The sleeper is short on purpose: a long-lived program in a process full of other tests is a
    /// burden on them, and one that outlives its limit by a mistake here must not outlive it by much.
    @Test func aProgramThatDoesNotEndIsStoppedAndSaidSo() async throws {
        let stuck = try await SuitePrograms.run("/bin/sleep", ["20"], ["PATH": "/usr/bin:/bin"], limit: 1)
        #expect(stuck.code != 0)
        #expect(stuck.err.contains("ran longer than 1 s and was stopped"), "\(stuck.all)")
        // stopped at its limit, not at its own end: timed where the program ended
        #expect(stuck.seconds < 10, "\(stuck.seconds)")
        // and one that ends is told by its own end, however many are run one after another
        for _ in 0..<20 {
            #if canImport(Darwin)
            // AN EXPERIMENT, not for merging: on macOS these twenty starts go through the core's
            // launcher with the sh in between, as on main, but WITHOUT a session of their own.
            // Everything else is as on main. The question is which part of starting programs through
            // the launcher slows the second process of the Mac app's smoke test, which begins now.
            #expect(await Self.startedWithoutASession("/usr/bin/true") == 0)
            #else
            #expect(try await SuitePrograms.run("/usr/bin/true", [], [:]).code == 0)
            #endif
        }
        // the experiment's helper, run once on every platform so that it is built and tried everywhere
        #expect(await Self.startedWithoutASession("/usr/bin/true") == 0)
    }

    /// As the suite checks start a program (a one-line sh that becomes the program, three threads),
    /// in the session of this process and not one of its own.
    static func startedWithoutASession(_ program: String) async -> Int32 {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                guard let child = try? Launcher.Detached(spawning: "/bin/sh",
                                                         ["-c", #"cd "$1" || exit 97; from="$2"; shift 2; exec "$@" < "$from""#, "sh",
                                                          ".", "/dev/null", program],
                                                         environment: [:], captureErrors: true, experimentWithoutASession: true) else {
                    return continuation.resume(returning: -1)
                }
                let over = DispatchSemaphore(value: 0)
                Thread.detachNewThread { _ = over.wait(timeout: .now() + 120) }
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    _ = child.errorOutput?.readDataToEndOfFile()
                    done.signal()
                }
                _ = child.output.readDataToEndOfFile()
                done.wait()
                child.outputEnded()
                let code = child.exitCode(timeout: .now() + 10) ?? -1
                over.signal()
                continuation.resume(returning: code)
            }
        }
    }

    @Test func theSuitesProgramsHoldTheirContractsOverARealBus() async throws {
        guard let builtBocka = SuitePrograms.program("DOJO_CONTRACT_BOCKA", "bocka") else { return }

        // A folder of this test's own: the programs as an install puts them, a plan, and Bocka's
        // settings and locks, so that nothing of the person running the test is read or written.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-contract-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        // Links, as an install makes them, and not copies: a program this process has just written can be
        // "busy" for a moment when another test starts a process of its own, and then cannot be run.
        let bocka = bin.appendingPathComponent("bocka").path
        try fm.createSymbolicLink(atPath: bocka, withDestinationPath: builtBocka)
        // Bocka is the relay when it is called by this name.
        try fm.createSymbolicLink(atPath: bin.appendingPathComponent("bocka-relay").path, withDestinationPath: builtBocka)
        // The `dojo` command is the tool script called by that name.
        let tools = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/dojo-mcp.py").path
        let dojo = bin.appendingPathComponent("dojo").path
        try fm.createSymbolicLink(atPath: dojo, withDestinationPath: tools)

        let plan = root.appendingPathComponent("plan").path
        let path = Self.environment["PATH"] ?? "/usr/bin:/bin"
        let plain = ["PATH": path, "HOME": root.path, "BOCKA_CONFIG_DIR": root.appendingPathComponent("config").path,
                     "BOCKA_LOCK_DIR": root.appendingPathComponent("locks").path, "BOCKA_STORE": plan]
        #expect(try await SuitePrograms.run(bocka, ["init", plan, "--name", "Contract"], plain).code == 0)
        #expect(try await SuitePrograms.run(bocka, ["project", "new", "T", "Test"], plain).code == 0)
        for title in ["One", "Two", "Three"] {
            #expect(try await SuitePrograms.run(bocka, ["new", "--parent", "T", "--title", title], plain).code == 0)
        }

        // The relay runs one program the owner configured, with a bare environment of its own. That
        // program is a few lines that give Bocka this test's plan and then become `bocka-relay`.
        let relayProgram = root.appendingPathComponent("relay-program").path
        let script = """
        #!/bin/sh
        BOCKA_STORE='\(plan)' BOCKA_CONFIG_DIR='\(plain["BOCKA_CONFIG_DIR"]!)' BOCKA_LOCK_DIR='\(plain["BOCKA_LOCK_DIR"]!)' \\
          exec '\(bin.appendingPathComponent("bocka-relay").path)' "$@"

        """
        try script.write(toFile: relayProgram, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: relayProgram)
        let relayConfig = root.appendingPathComponent("relay")
        try (relayProgram + "\n").write(to: relayConfig, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: relayConfig.path)

        // The relay's program is run once here first, where a busy file is waited out: the bus runs it
        // without waiting, as it should.
        // A file written a moment ago can be "busy" while a process another test started still holds it
        // open on its way to becoming its own program: the shell then says it cannot run it (126).
        var direct = try await SuitePrograms.run(relayProgram, ["show", "T1"], ["PATH": path, "HOME": root.path, "RELAY_PANE": "worker"])
        for _ in 0..<40 where direct.code == 126 {
            try? await Task.sleep(nanoseconds: 25_000_000)
            direct = try await SuitePrograms.run(relayProgram, ["show", "T1"], ["PATH": path, "HOME": root.path, "RELAY_PANE": "worker"])
        }
        #expect(direct.code == 0 && direct.out.contains("title: One"), "\(direct.all)")

        // The bus, with no window: two panes, served over loopback HTTP as the app serves it.
        let bus = Bus()
        bus.submitDelay = 0
        bus.relayConfig = relayConfig
        let workerIO = MockIO(), helperIO = MockIO()
        let worker = bus.add(name: "worker", kind: .shell, io: workerIO)
        _ = bus.add(name: "helper", kind: .shell, io: helperIO)
        let server = try BusServer(port: 0) { path, token, body in bus.handle(path: path, token: token, body: body) }
        server.deferred = { path, token, body, reply in bus.relay(path: path, token: token, body: body, reply: reply) }
        let started: Error? = await withCheckedContinuation { continuation in
            server.start { continuation.resume(returning: $0) }
        }
        #expect(started == nil)
        defer { server.stop() }
        let port = try #require(server.port)
        func pane(_ name: String, token: String?) -> [String: String] {
            var environment = ["PATH": path, "HOME": root.path, "DOJO_PORT": String(port), "DOJO_PANE": name]
            environment["DOJO_TOKEN"] = token
            return environment
        }

        // 1. The dojo command and the bus: who is here, and a message from one pane typed into another.
        let panes = try await SuitePrograms.run(dojo, ["panes"], pane("worker", token: worker))
        #expect(panes.code == 0, "\(panes.all)")
        #expect(panes.out.contains("worker") && panes.out.contains("helper"), "\(panes.all)")
        let sent = try await SuitePrograms.run(dojo, ["send", "helper", "a line from the contract check"], pane("worker", token: worker))
        #expect(sent.code == 0, "\(sent.all)")
        #expect(await eventually { helperIO.typed.contains("[from: worker] a line from the contract check") }, "\(helperIO.typed)")
        #expect(workerIO.typed.isEmpty, "the sender's own pane was typed into: \(workerIO.typed)")
        // Without the pane's token the bus is not spoken to.
        let stranger = try await SuitePrograms.run(dojo, ["panes"], pane("worker", token: nil))
        #expect(stranger.code != 0, "\(stranger.all)")

        // 2. A pane claims an item through the bus and the relay. The claim is made under the pane's
        //    own name, which the bus takes from the token, and a word the relay does not allow is refused.
        let claimed = try await SuitePrograms.run(dojo, ["relay", "claim", "T1"], pane("worker", token: worker))
        #expect(claimed.code == 0, "\(claimed.all)")
        #expect(claimed.out.contains("T1 claimed by worker"), "\(claimed.all)")
        let shown = try await SuitePrograms.run(bocka, ["show", "T1"], plain)
        #expect(shown.out.contains("claimed_by: worker"), "\(shown.all)")
        let refused = try await SuitePrograms.run(dojo, ["relay", "set", "T1", "title=Changed"], pane("worker", token: worker))
        #expect(refused.code != 0, "\(refused.all)")
        #expect(refused.all.contains("refused"), "\(refused.all)")
        #expect(try await SuitePrograms.run(bocka, ["show", "T1"], plain).out.contains("title: One"))
        // The pane reads the same plan back through the relay.
        let read = try await SuitePrograms.run(dojo, ["relay", "show", "T1"], pane("worker", token: worker))
        #expect(read.code == 0 && read.out.contains("claimed_by: worker"), "\(read.all)")

        // 3. Two agents that ask for work in the same moment each get an item, and not the same one.
        async let first = SuitePrograms.run(bocka, ["ready", "--claim", "--as", "first"], plain)
        async let second = SuitePrograms.run(bocka, ["ready", "--claim", "--as", "second"], plain)
        let (a, b) = try await (first, second)
        #expect(a.code == 0 && b.code == 0, "\(a.all) \(b.all)")
        #expect(a.out.contains("claimed by first") && b.out.contains("claimed by second"), "\(a.all) \(b.all)")
        let taken = [a.out, b.out].map { $0.split(separator: " ").first.map(String.init) ?? "" }
        #expect(Set(taken) == ["T2", "T3"], "\(taken)")
    }

    /// The hook events one pane posted, in the order the bus took them.
    private final class Hooks: @unchecked Sendable {
        private let lock = NSLock()
        private var events: [String] = []
        func took(_ body: Data) {
            guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any],
                  let name = object["hook_event_name"] as? String else { return }
            lock.lock(); events.append(name); lock.unlock()
        }
        var names: [String] { lock.lock(); defer { lock.unlock() }; return events }
    }

    /// 4. Deshi runs one turn as a pane of the bus against a stand-in model server. The bus must hear
    ///    of it as it hears of any harness: the session starting, the turn running, the turn ending.
    @Test func deshiTellsTheBusOfItsTurn() async throws {
        guard let deshi = SuitePrograms.program("DOJO_CONTRACT_DESHI", "deshi") else { return }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-contract-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true)
        let path = Self.environment["PATH"] ?? "/usr/bin:/bin"

        let model = try await SuitePrograms.startModelServer(in: root, path: path)
        defer { model.server.stop() }
        let modelPort = model.port

        let bus = Bus()
        bus.submitDelay = 0
        let token = bus.add(name: "agent", kind: .deshi, io: MockIO())
        #expect(bus.info("agent")?.state == .starting)
        let hooks = Hooks()
        let server = try BusServer(port: 0) { path, token, body in
            let reply = bus.handle(path: path, token: token, body: body)
            // Only what the bus took: a hook under a wrong token is answered with a refusal and is not counted.
            if path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "hook", reply.0 == 200 { hooks.took(body) }
            return reply
        }
        let started: Error? = await withCheckedContinuation { continuation in
            server.start { continuation.resume(returning: $0) }
        }
        #expect(started == nil)
        defer { server.stop() }
        let port = try #require(server.port)

        let turn = try await SuitePrograms.run(deshi, ["--url", "http://127.0.0.1:\(modelPort)/v1", "--model", "test", "--no-session", "-p", "Say done."],
                                 ["PATH": path, "HOME": root.path, "DOJO_TOKEN": token, "DOJO_PORT": String(port), "DOJO_PANE": "agent"],
                                 in: root.appendingPathComponent("work"))
        #expect(turn.code == 0, "\(turn.all)")
        #expect(turn.out.contains("Done."), "\(turn.all)")

        #expect(await eventually { hooks.names.contains("Stop") }, "\(hooks.names)")
        let names = hooks.names
        let start = try #require(names.firstIndex(of: "SessionStart"), "\(names)")
        let running = try #require(names.firstIndex(of: "UserPromptSubmit"), "\(names)")
        let stop = try #require(names.lastIndex(of: "Stop"), "\(names)")
        #expect(start < running && running < stop, "\(names)")
        // The session started and the turn ended: the pane is idle, and no longer starting.
        #expect(bus.info("agent")?.state == .idle)
    }

    /// 5. The hook script, called as each harness calls it. A harness hands the tool script one event
    ///    as JSON on its standard input, in the harness's own words; the bus must end up knowing the
    ///    pane's state. The events have the shapes the harnesses send, with made-up values: they are
    ///    not recordings of a session. No built program is needed, so this part always runs.
    @Test func theHookScriptMovesAPanesStateAsEachHarnessCallsIt() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-contract-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let path = Self.environment["PATH"] ?? "/usr/bin:/bin"
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/dojo-mcp.py").path

        let bus = Bus()
        bus.submitDelay = 0
        let tokens = ["claude-1": bus.add(name: "claude-1", kind: .claude, io: MockIO()),
                      "codex-1": bus.add(name: "codex-1", kind: .codex, io: MockIO()),
                      "agy-1": bus.add(name: "agy-1", kind: .agy, io: MockIO())]
        let server = try BusServer(port: 0) { path, token, body in bus.handle(path: path, token: token, body: body) }
        let started: Error? = await withCheckedContinuation { continuation in
            server.start { continuation.resume(returning: $0) }
        }
        #expect(started == nil)
        defer { server.stop() }
        let port = try #require(server.port)

        func json(_ event: [String: Any]) throws -> String {
            String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
        }
        /// One event handed to the script for a pane, and the state the bus has for the pane after it.
        ///
        /// The script gives the bus one second to answer and never fails its harness over it: a hook
        /// must not hold a harness up. In the app the bus answers in milliseconds. Here it answers on
        /// the main actor of a process that runs hundreds of other tests at the same moment, and an
        /// event can go unanswered. So an event that did not bring the state it must is handed over
        /// again, a few times, as no harness would: that is this test's surroundings, not the contract.
        func hook(_ pane: String, _ words: [String], _ event: [String: Any], _ more: [String: String] = [:],
                  to wanted: PaneState) async throws -> (SuitePrograms.Ran, PaneState?) {
            var environment = ["PATH": path, "HOME": root.path, "TMPDIR": root.path, "DOJO_PORT": String(port),
                               "DOJO_PANE": pane, "DOJO_TOKEN": tokens[pane]!]
            environment.merge(more) { $1 }
            var ran = try await SuitePrograms.run("/usr/bin/env", ["python3", script] + words, environment, input: try json(event))
            for _ in 0..<5 where bus.info(pane)?.state != wanted {
                ran = try await SuitePrograms.run("/usr/bin/env", ["python3", script] + words, environment, input: try json(event))
            }
            return (ran, bus.info(pane)?.state)
        }

        // Claude Code: snake_case events, the command `dojo hook`.
        func claude(_ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
            var event: [String: Any] = ["session_id": "00000000-0000-4000-8000-000000000001", "cwd": "/work",
                                        "transcript_path": "/work/.transcripts/session.jsonl", "hook_event_name": name]
            event.merge(more) { $1 }
            return event
        }
        #expect(bus.info("claude-1")?.state == .starting)
        #expect(try await hook("claude-1", ["hook"], claude("SessionStart", ["source": "startup", "model": "a-model"]), to: .idle).1 == .idle)
        #expect(try await hook("claude-1", ["hook"], claude("UserPromptSubmit", ["prompt": "Do the thing."]), to: .running).1 == .running)
        #expect(try await hook("claude-1", ["hook"], claude("PermissionRequest", ["tool_name": "Bash", "tool_input": ["command": "ls"]]), to: .prompt).1 == .prompt)
        // A tool that read a large file: its result is more than the bus takes in one body, and the
        // pane's state must reach the bus all the same.
        let large = String(repeating: "x", count: 2 << 20)
        let after = try await hook("claude-1", ["hook"], claude("PostToolUse", ["tool_name": "Read", "tool_input": ["file_path": "/work/big"],
                                                                                "tool_response": ["content": large]]), to: .running)
        #expect(after.0.code == 0, "\(after.0.all.prefix(300))")
        #expect(after.1 == .running)
        #expect(try await hook("claude-1", ["hook"], claude("Notification", ["notification_type": "permission_prompt", "message": "May I?"]), to: .prompt).1 == .prompt)
        #expect(try await hook("claude-1", ["hook"], claude("Stop", ["stop_hook_active": false]), to: .idle).1 == .idle)
        // What is not an event does not fail the harness, and changes nothing.
        let nonsense = try await SuitePrograms.run("/usr/bin/env", ["python3", script, "hook"],
                                                   ["PATH": path, "HOME": root.path, "DOJO_PORT": String(port), "DOJO_PANE": "claude-1",
                                                    "DOJO_TOKEN": tokens["claude-1"]!], input: "not json")
        #expect(nonsense.code == 0, "\(nonsense.all)")
        #expect(bus.info("claude-1")?.state == .idle)

        // Codex: the same command; a turn the owner interrupts ends idle.
        #expect(bus.info("codex-1")?.state == .starting)
        #expect(try await hook("codex-1", ["hook"], ["hook_event_name": "SessionStart", "session_id": "codex-session-1", "model": "a-model"], to: .idle).1 == .idle)
        #expect(try await hook("codex-1", ["hook"], ["hook_event_name": "UserPromptSubmit", "session_id": "codex-session-1", "prompt": "Do it."], to: .running).1 == .running)
        #expect(try await hook("codex-1", ["hook"], ["hook_event_name": "Interrupt", "session_id": "codex-session-1"], to: .idle).1 == .idle)
        // One pane's events never move another's.
        #expect(bus.info("claude-1")?.state == .idle && bus.info("agy-1")?.state == .starting)

        // The Antigravity CLI: camelCase events and names of its own, the command `dojo hook agy`, and one
        // JSON object printed back for every event. This test stands in for the pane's own agy process.
        let agyEnvironment = ["DOJO_HARNESS": "agy", "DOJO_AGY_PID": String(ProcessInfo.processInfo.processIdentifier)]
        func agy(_ name: String, _ more: [String: Any] = [:]) -> [String: Any] {
            var event: [String: Any] = ["conversationId": "00000000-0000-4000-8000-000000000002", "cwd": "/work",
                                        "hookEventName": name, "modelName": "a-model", "workspacePaths": ["/work"]]
            event.merge(more) { $1 }
            return event
        }
        func reply(_ ran: SuitePrograms.Ran) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(ran.out.utf8))) as? [String: Any]
        }
        let began = try await hook("agy-1", ["hook", "agy"], agy("SessionStart"), agyEnvironment, to: .idle)
        #expect(began.0.code == 0 && reply(began.0) != nil, "\(began.0.all)")
        #expect(began.1 == .idle)
        #expect(try await hook("agy-1", ["hook", "agy"], agy("PreInvocation", ["invocationNum": 0, "lastUserInput": "Do it."]), agyEnvironment, to: .running).1 == .running)
        let question = try await hook("agy-1", ["hook", "agy"], agy("PreToolUse", ["stepIdx": 3, "toolCall": ["id": "t1", "name": "ask_question"]]), agyEnvironment, to: .prompt)
        #expect(question.1 == .prompt)
        // The question is let through to its dialog; no other tool is ever allowed this way.
        #expect(reply(question.0)?["decision"] as? String == "allow", "\(question.0.all)")
        let tool = try await hook("agy-1", ["hook", "agy"], agy("PreToolUse", ["stepIdx": 4, "toolCall": ["id": "t2", "name": "run_command"]]), agyEnvironment, to: .prompt)
        #expect(reply(tool.0)?["decision"] == nil, "\(tool.0.all)")
        // Another tool that ends while the question waits leaves the pane at its prompt; the question's own end moves it on.
        #expect(try await hook("agy-1", ["hook", "agy"], agy("PostToolUse", ["stepIdx": 4, "toolCall": ["id": "t2", "name": "run_command"]]), agyEnvironment, to: .prompt).1 == .prompt)
        #expect(try await hook("agy-1", ["hook", "agy"], agy("PostToolUse", ["stepIdx": 3, "toolCall": ["id": "t1", "name": "ask_question"]]), agyEnvironment, to: .running).1 == .running)
        #expect(try await hook("agy-1", ["hook", "agy"], agy("Stop", ["terminationReason": "NO_TOOL_CALL", "fullyIdle": true]), agyEnvironment, to: .idle).1 == .idle)
    }
}
