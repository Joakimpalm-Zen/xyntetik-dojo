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

    /// A program's path from the environment, or nil with the skip said, or recorded as a failure
    /// when the programs are required.
    private func program(_ variable: String, _ what: String) -> String? {
        if let path = Self.environment[variable], !path.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: path) else {
                Issue.record("\(variable) names \(path), which is not a program that can be run")
                return nil
            }
            return path
        }
        if Self.environment["DOJO_CONTRACT_REQUIRED"] == "1" {
            Issue.record("\(variable) is not set, and DOJO_CONTRACT_REQUIRED=1 says the contract checks must run: no built \(what)")
        } else {
            print("ContractTests SKIPPED: \(variable) does not name a built \(what)")
        }
        return nil
    }

    private struct Ran {
        var code: Int32
        var out: String
        var err: String
        var all: String { out + err }
    }

    /// Starts a process. A file written a moment ago, such as the relay's small program here, can be
    /// "busy" while a process another test started still holds it open on its way to becoming its own
    /// program: that one error is waited out, every other one is thrown at once.
    private static func start(_ process: Process) throws {
        for attempt in 0... {
            do {
                return try process.run()
            } catch let error as NSError where attempt < 40 && Self.isBusy(error) {
                usleep(25_000)
            }
        }
    }

    private static func isBusy(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(ETXTBSY) }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isBusy) ?? false
    }

    /// Runs a program to its end without holding the main actor, which the bus answers on.
    ///
    /// The process says itself when it has ended, through its termination handler. Waiting for it with
    /// `waitUntilExit` on another thread than the one that started it can miss the end on macOS and
    /// never return. A program that runs longer than `limit` is stopped, and the result says so: a
    /// stuck program fails its check and does not hang the run.
    private func run(_ program: String, _ arguments: [String], _ environment: [String: String], in directory: URL? = nil,
                     limit: TimeInterval = 120) async throws -> Ran {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = environment
        if let directory { process.currentDirectoryURL = directory }
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        try Self.start(process)
        let pid = process.processIdentifier
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                // The reads below end when the program does, so ending the program is what a time limit is.
                nonisolated(unsafe) var stopped = false
                let watch = DispatchWorkItem {
                    stopped = true
                    kill(pid, SIGKILL)
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: watch)
                // Both pipes are read to their ends before the wait, so a long answer cannot fill one.
                let errors = DispatchQueue(label: "contract.stderr")
                nonisolated(unsafe) var errData = Data()
                let done = DispatchSemaphore(value: 0)
                errors.async {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    done.signal()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                done.wait()
                let ended = exited.wait(timeout: .now() + 10) == .success
                watch.cancel()
                var said = String(decoding: errData, as: UTF8.self)
                if stopped { said += "\n\(program) ran longer than \(Int(limit)) s and was stopped" }
                if !ended { said += "\n\(program) closed its output and was not seen to end" }
                continuation.resume(returning: Ran(code: stopped || !ended ? -1 : process.terminationStatus,
                                                   out: String(decoding: outData, as: UTF8.self), err: said))
            }
        }
    }

    /// Waits for something the bus does a moment after it has answered, such as typing into a pane.
    private func eventually(_ what: () -> Bool) async -> Bool {
        for _ in 0..<100 {
            if what() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return what()
    }

    /// A program that does not end is stopped at the limit and its check fails; the run does not hang.
    @Test func aProgramThatDoesNotEndIsStoppedAndSaidSo() async throws {
        let began = Date()
        let stuck = try await run("/bin/sleep", ["60"], ["PATH": "/usr/bin:/bin"], limit: 1)
        #expect(stuck.code != 0)
        #expect(stuck.err.contains("ran longer than 1 s and was stopped"), "\(stuck.all)")
        #expect(Date().timeIntervalSince(began) < 30)
        // and one that ends is told by its own end, however many are run one after another
        for _ in 0..<50 {
            #expect(try await run("/usr/bin/true", [], [:]).code == 0)
        }
    }

    @Test func theSuitesProgramsHoldTheirContractsOverARealBus() async throws {
        guard let builtBocka = program("DOJO_CONTRACT_BOCKA", "bocka") else { return }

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
        #expect(try await run(bocka, ["init", plan, "--name", "Contract"], plain).code == 0)
        #expect(try await run(bocka, ["project", "new", "T", "Test"], plain).code == 0)
        for title in ["One", "Two", "Three"] {
            #expect(try await run(bocka, ["new", "--parent", "T", "--title", title], plain).code == 0)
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
        let direct = try await run(relayProgram, ["show", "T1"], ["PATH": path, "HOME": root.path, "RELAY_PANE": "worker"])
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
        let panes = try await run(dojo, ["panes"], pane("worker", token: worker))
        #expect(panes.code == 0, "\(panes.all)")
        #expect(panes.out.contains("worker") && panes.out.contains("helper"), "\(panes.all)")
        let sent = try await run(dojo, ["send", "helper", "a line from the contract check"], pane("worker", token: worker))
        #expect(sent.code == 0, "\(sent.all)")
        #expect(await eventually { helperIO.typed.contains("[from: worker] a line from the contract check") }, "\(helperIO.typed)")
        #expect(workerIO.typed.isEmpty, "the sender's own pane was typed into: \(workerIO.typed)")
        // Without the pane's token the bus is not spoken to.
        let stranger = try await run(dojo, ["panes"], pane("worker", token: nil))
        #expect(stranger.code != 0, "\(stranger.all)")

        // 2. A pane claims an item through the bus and the relay. The claim is made under the pane's
        //    own name, which the bus takes from the token, and a word the relay does not allow is refused.
        let claimed = try await run(dojo, ["relay", "claim", "T1"], pane("worker", token: worker))
        #expect(claimed.code == 0, "\(claimed.all)")
        #expect(claimed.out.contains("T1 claimed by worker"), "\(claimed.all)")
        let shown = try await run(bocka, ["show", "T1"], plain)
        #expect(shown.out.contains("claimed_by: worker"), "\(shown.all)")
        let refused = try await run(dojo, ["relay", "set", "T1", "title=Changed"], pane("worker", token: worker))
        #expect(refused.code != 0, "\(refused.all)")
        #expect(refused.all.contains("refused"), "\(refused.all)")
        #expect(try await run(bocka, ["show", "T1"], plain).out.contains("title: One"))
        // The pane reads the same plan back through the relay.
        let read = try await run(dojo, ["relay", "show", "T1"], pane("worker", token: worker))
        #expect(read.code == 0 && read.out.contains("claimed_by: worker"), "\(read.all)")

        // 3. Two agents that ask for work in the same moment each get an item, and not the same one.
        async let first = run(bocka, ["ready", "--claim", "--as", "first"], plain)
        async let second = run(bocka, ["ready", "--claim", "--as", "second"], plain)
        let (a, b) = try await (first, second)
        #expect(a.code == 0 && b.code == 0, "\(a.all) \(b.all)")
        #expect(a.out.contains("claimed by first") && b.out.contains("claimed by second"), "\(a.all) \(b.all)")
        let taken = [a.out, b.out].map { $0.split(separator: " ").first.map(String.init) ?? "" }
        #expect(Set(taken) == ["T2", "T3"], "\(taken)")
    }

    /// A few lines that stand in for a model server: they list one model and answer every chat with
    /// one streamed word. Python, since the `dojo` command already needs it. Prints its port first.
    private static let modelServer = #"""
    import http.server, json

    class Stand(http.server.BaseHTTPRequestHandler):
        def log_message(self, *a): pass
        def answer(self, kind, body):
            data = body.encode()
            self.send_response(200)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(data)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(data)
        def do_GET(self):
            if self.path.startswith("/v1/models"):
                self.answer("application/json", json.dumps({"data": [{"id": "test", "context_window": 32768, "max_tokens": 4096}]}))
            else:
                self.answer("application/json", "{}")
        def do_POST(self):
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            if self.path.startswith("/v1/chat/completions"):
                reply = {"choices": [{"delta": {"content": "Done."}, "finish_reason": "stop"}]}
                self.answer("text/event-stream", "data: " + json.dumps(reply) + "\n\ndata: [DONE]\n\n")
            else:
                self.answer("application/json", "{}")

    server = http.server.HTTPServer(("127.0.0.1", 0), Stand)
    print(server.server_port, flush=True)
    server.serve_forever()

    """#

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
        guard let deshi = program("DOJO_CONTRACT_DESHI", "deshi") else { return }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-contract-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("work"), withIntermediateDirectories: true)
        let path = Self.environment["PATH"] ?? "/usr/bin:/bin"

        // The stand-in model server, on a free port it says on its first line.
        let script = root.appendingPathComponent("model-server.py")
        try Self.modelServer.write(to: script, atomically: true, encoding: .utf8)
        let model = Process()
        model.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        model.arguments = ["python3", script.path]
        model.environment = ["PATH": path]
        let said = Pipe()
        model.standardOutput = said
        model.standardError = FileHandle.nullDevice
        try model.run()
        defer { model.terminate() }
        let first: String = await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var line = Data()
                while !line.contains(0x0A) {
                    let more = said.fileHandleForReading.availableData
                    if more.isEmpty { break }
                    line.append(more)
                }
                continuation.resume(returning: String(decoding: line, as: UTF8.self))
            }
        }
        let modelPort = try #require(Int(first.trimmingCharacters(in: .whitespacesAndNewlines)), "the stand-in server said: \(first)")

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

        let turn = try await run(deshi, ["--url", "http://127.0.0.1:\(modelPort)/v1", "--model", "test", "--no-session", "-p", "Say done."],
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
}
