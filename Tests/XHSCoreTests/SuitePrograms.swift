import Foundation
import Testing
@testable import XHSCore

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

    /// Runs a program to its end without holding the main actor, which a bus in the test answers on:
    /// `TestProgram.run` on a thread of its own. Always through its one-line `sh`, so that a program
    /// that cannot be started gives a status and what the shell said, as the checks expect. `input` is
    /// what the program reads on its standard input, for one that is handed an event there. A program
    /// that runs longer than `limit` is stopped, and the result says so.
    static func run(_ program: String, _ arguments: [String], _ environment: [String: String], in directory: URL? = nil,
                    input: String? = nil, limit: TimeInterval = 120) async throws -> Ran {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(with: Result {
                    let ended = try TestProgram.run(program, arguments, environment: environment, input: input.map { Data($0.utf8) },
                                                    directory: directory?.path ?? ".", limit: limit)
                    var said = ended.said
                    if ended.stopped { said += "\n\(program) ran longer than \(Int(limit)) s and was stopped" }
                    if ended.unseen { said += "\n\(program) closed its output and was not seen to end" }
                    return Ran(code: ended.status, out: ended.text, err: said, seconds: ended.seconds)
                })
            }
        }
    }

    /// A few lines that stand in for a model server: they list one model and answer with one streamed
    /// word, optionally asking for a write on the first request. The first argument names the file
    /// that records each request. Prints its port first.
    static let modelServer = #"""
    import http.server, json, os, sys, threading, time

    # This server ends when the process that started it is gone, whatever became of that process: it is
    # told that process's number, and looks twice a second whether it is still its parent.
    def end_with(starter):
        while os.getppid() == starter:
            time.sleep(0.5)
        os._exit(0)
    threading.Thread(target=end_with, args=(int(sys.argv[2]),), daemon=True).start()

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
                    first = record.tell() == 0
                    record.write(body.replace(b"\n", b" ") + b"\n")
                reply = {"choices": [{"delta": {"content": "Done."}, "finish_reason": "stop"}]}
                if first and sys.argv[3] in ("write", "bash"):
                    args = json.dumps({"path": "result.txt", "content": "ready"})
                    if sys.argv[3] == "bash":
                        args = json.dumps({"command": "printf approved > result.txt"})
                    call = {"index": 0, "id": "call_1", "type": "function",
                            "function": {"name": sys.argv[3], "arguments": args}}
                    reply = {"choices": [{"delta": {"tool_calls": [call]}, "finish_reason": "tool_calls"}]}
                self.answer("text/event-stream", "data: " + json.dumps(reply) + "\n\ndata: [DONE]\n\n")
            else:
                self.answer("application/json", "{}")

    server = http.server.HTTPServer(("127.0.0.1", 0), Stand)
    print(server.server_port, flush=True)
    server.serve_forever()

    """#

    enum Request: String { case reply, write, bash }

    /// Starts the stand-in server in `folder`. The caller stops it; if the caller's whole process ends
    /// before it can, the server ends by itself within a second. `requests` is the file its chat
    /// requests are written to, a line each.
    static func startModelServer(in folder: URL, path: String, request: Request = .reply) async throws -> (server: Launcher.Detached, port: Int, requests: URL) {
        let script = folder.appendingPathComponent("model-server.py")
        try modelServer.write(to: script, atomically: true, encoding: .utf8)
        let requests = folder.appendingPathComponent("model-requests.jsonl")
        FileManager.default.createFile(atPath: requests.path, contents: nil)
        let server = try Launcher.Detached(spawning: "/usr/bin/env", ["python3", script.path, requests.path,
                                                                    "\(ProcessInfo.processInfo.processIdentifier)", request.rawValue],
                                           environment: ["PATH": path])
        let first: String = await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                var line = Data()
                while !line.contains(0x0A) {
                    let more = server.output.availableData
                    if more.isEmpty { break }
                    line.append(more)
                }
                continuation.resume(returning: String(decoding: line, as: UTF8.self))
            }
        }
        guard let port = Int(first.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            server.stop()
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "the stand-in model server said: \(first)"])
        }
        return (server, port, requests)
    }
}
