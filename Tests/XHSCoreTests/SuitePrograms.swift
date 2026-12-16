import Foundation
import Testing

/// What the checks of the suite's own programs share: finding a built program in the environment,
/// running one as a process, and a stand-in for a model server.
enum SuitePrograms {
    static let environment = ProcessInfo.processInfo.environment

    /// A program's path from the environment, or nil with the skip said, or recorded as a failure
    /// when the programs are required (`DOJO_CONTRACT_REQUIRED=1`).
    static func program(_ variable: String, _ what: String) -> String? {
        if let path = environment[variable], !path.isEmpty {
            guard FileManager.default.isExecutableFile(atPath: path) else {
                Issue.record("\(variable) names \(path), which is not a program that can be run")
                return nil
            }
            return path
        }
        if environment["DOJO_CONTRACT_REQUIRED"] == "1" {
            Issue.record("\(variable) is not set, and DOJO_CONTRACT_REQUIRED=1 says the checks of the suite's programs must run: no built \(what)")
        } else {
            print("SKIPPED: \(variable) does not name a built \(what)")
        }
        return nil
    }

    struct Ran {
        var code: Int32
        var out: String
        var err: String
        /// From its start to its end, measured where it ended: not after a wait for the main actor,
        /// which other tests share.
        var seconds: TimeInterval = 0
        var all: String { out + err }
    }

    /// Starts a process. A file written a moment ago, such as the relay's small program or the stand-in
    /// server's script, can be "busy" while a process another test started still holds it open on its
    /// way to becoming its own program: that one error is waited out, every other one is thrown at once.
    static func start(_ process: Process) throws {
        for attempt in 0... {
            do {
                return try process.run()
            } catch let error as NSError where attempt < 40 && isBusy(error) {
                usleep(25_000)
            }
        }
    }

    private static func isBusy(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain { return error.code == Int(ETXTBSY) }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isBusy) ?? false
    }

    /// Runs a program to its end without holding the main actor, which a bus in the test answers on.
    ///
    /// The process says itself when it has ended, through its termination handler. Waiting for it with
    /// `waitUntilExit` on another thread than the one that started it can miss the end on macOS and
    /// never return. A program that runs longer than `limit` is stopped, and the result says so: a
    /// stuck program fails its check and does not hang the run.
    static func run(_ program: String, _ arguments: [String], _ environment: [String: String], in directory: URL? = nil,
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
        let began = Date()
        try start(process)
        let pid = process.processIdentifier
        // Threads of this helper's own, not the shared dispatch queues: on a busy machine those queues
        // can be held for a long time by other tests, and a limit that waits for one of them is no limit.
        // The reads below end when the program does, so ending the program is what a time limit is.
        let stopped = Flag()
        let over = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            if over.wait(timeout: .now() + limit) == .timedOut {
                stopped.set()
                kill(pid, SIGKILL)
            }
        }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                // Both pipes are read to their ends before the wait, so a long answer cannot fill one.
                nonisolated(unsafe) var errData = Data()
                let done = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    errData = err.fileHandleForReading.readDataToEndOfFile()
                    done.signal()
                }
                let outData = out.fileHandleForReading.readDataToEndOfFile()
                done.wait()
                let ended = exited.wait(timeout: .now() + 10) == .success
                over.signal()
                let seconds = Date().timeIntervalSince(began)
                var said = String(decoding: errData, as: UTF8.self)
                if stopped.isSet { said += "\n\(program) ran longer than \(Int(limit)) s and was stopped" }
                if !ended { said += "\n\(program) closed its output and was not seen to end" }
                continuation.resume(returning: Ran(code: stopped.isSet || !ended ? -1 : process.terminationStatus,
                                                   out: String(decoding: outData, as: UTF8.self), err: said, seconds: seconds))
            }
        }
    }

    /// Set from one thread and read from another.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// A few lines that stand in for a model server: they list one model and answer every chat with
    /// one streamed word. Each chat request's body is added as a line to the file named as the first
    /// argument. Python, since the `dojo` command already needs it. Prints its port first.
    static let modelServer = #"""
    import http.server, json, sys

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
            body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
            if self.path.startswith("/v1/chat/completions"):
                with open(sys.argv[1], "ab") as record:
                    record.write(body.replace(b"\n", b" ") + b"\n")
                reply = {"choices": [{"delta": {"content": "Done."}, "finish_reason": "stop"}]}
                self.answer("text/event-stream", "data: " + json.dumps(reply) + "\n\ndata: [DONE]\n\n")
            else:
                self.answer("application/json", "{}")

    server = http.server.HTTPServer(("127.0.0.1", 0), Stand)
    print(server.server_port, flush=True)
    server.serve_forever()

    """#

    /// Starts the stand-in server in `folder`. The caller ends the process. `requests` is the file its
    /// chat requests are written to, a line each.
    static func startModelServer(in folder: URL, path: String) async throws -> (process: Process, port: Int, requests: URL) {
        let script = folder.appendingPathComponent("model-server.py")
        try modelServer.write(to: script, atomically: true, encoding: .utf8)
        let requests = folder.appendingPathComponent("model-requests.jsonl")
        FileManager.default.createFile(atPath: requests.path, contents: nil)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, requests.path]
        process.environment = ["PATH": path]
        let said = Pipe()
        process.standardOutput = said
        process.standardError = FileHandle.nullDevice
        try start(process)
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
        guard let port = Int(first.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            process.terminate()
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "the stand-in model server said: \(first)"])
        }
        return (process, port, requests)
    }
}
