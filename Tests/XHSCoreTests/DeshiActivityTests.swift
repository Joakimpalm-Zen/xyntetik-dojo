import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct DeshiActivityTests {
    @MainActor private final class Worker {
        let bus = Bus()
        let assignment = UUID()
        let run = UUID().uuidString.lowercased()
        let approval = UUID().uuidString.lowercased()
        let token: String

        init() {
            token = bus.add(name: "worker", kind: .deshi, assignment: assignment)
        }

        var activity: DeshiActivity? { bus.info("worker")?.activity }

        func send(_ name: String, _ seq: Int, _ fields: [String: Any] = [:]) throws {
            var event: [String: Any] = ["hook_event_name": name, "seq": seq, "v": 1,
                                        "assignment_id": assignment.uuidString.lowercased()]
            if name != "SessionStart" { event["run_id"] = run }
            event.merge(fields) { _, rhs in rhs }
            let result = bus.handle(path: "/hook", token: token, body: try JSONSerialization.data(withJSONObject: event))
            #expect(result.status == 200)
        }
    }

    @Test func terminalDecisionBelongsToOneRequestAndNeverWritesToTheTerminal() throws {
        let w = Worker()
        let io = MockIO()
        w.bus.attach(io, to: "worker")
        try w.send("SessionStart", 1, ["permission_mode": "manual", "unattended": false, "session_id": "example"])
        #expect(w.bus.sessionId("worker") == nil)
        #expect(w.activity?.mode == .manual)
        try w.send("UserPromptSubmit", 2, ["permission_mode": "plan", "session_id": "example"])
        #expect(w.activity?.mode == .plan)
        try w.send("PermissionRequest", 3, ["tool": "edit", "approval_id": w.approval, "paths": ["src/main.swift"]])
        #expect(w.activity?.pending?.paths == ["src/main.swift"])
        #expect(w.activity?.notice == "Review edit in the terminal")
        #expect(w.bus.info("worker")?.state == .prompt)
        let answer: [String: Any] = ["tool": "edit", "approval_id": w.approval, "decision": "deny", "by": "terminal"]
        try w.send("PermissionResolved", 4, answer.merging(["approval_id": UUID().uuidString.lowercased()]) { _, b in b })
        try w.send("PermissionResolved", 5, answer.merging(["by": "peer"]) { _, b in b })
        #expect(w.activity?.pending != nil)
        #expect(w.bus.info("worker")?.state == .prompt)
        try w.send("PermissionResolved", 6, answer)
        #expect(w.activity?.pending == nil)
        #expect(w.activity?.decision == .deny)
        #expect(io.written.isEmpty)
        #expect(w.bus.info("worker")?.state == .running)
        try w.send("Stop", 7, ["stop_kind": "turn_ended"])
        #expect(w.activity?.stop == .turnEnded)
        #expect(w.activity?.notice == nil)
        #expect(w.bus.info("worker")?.state == .idle)
    }

    @Test func resolvingARequestStillWaitsForTheComposer() throws {
        let w = Worker()
        let io = MockIO(kind: .deshi)
        w.bus.submitDelay = 0
        w.bus.attach(io, to: "worker")
        let peer = w.bus.add(name: "peer", kind: .claude)
        try w.send("UserPromptSubmit", 1)
        try w.send("PermissionRequest", 2, ["tool": "bash", "approval_id": w.approval])
        let request = body(["pane": "worker", "text": "next"])
        #expect(w.bus.handle(path: "/send", token: peer, body: request).status == 200)
        #expect(io.written.isEmpty)
        io.screen = "Allow bash?"
        try w.send("PermissionResolved", 3, ["tool": "bash", "approval_id": w.approval,
                                              "decision": "allow_once", "by": "terminal"])
        #expect(w.bus.info("worker")?.state == .running)
        #expect(io.written.isEmpty)
        io.screen = "──────────────────\n❯ \n──────────────────\nDeshi · local · ctx 1k/8k"
        w.bus.tick()
        #expect(io.typed.contains("[from: peer] next"))
    }

    @Test func staleEventsAndForeignAssignmentsDoNotReplaceTheCurrentRun() throws {
        let w = Worker()
        try w.send("UserPromptSubmit", 10, ["permission_mode": "manual"])
        try w.send("Stop", 9, ["stop_kind": "cancelled"])
        try w.send("Stop", 11, ["stop_kind": "error", "run_id": UUID().uuidString.lowercased()])
        try w.send("Stop", 12, ["stop_kind": "error", "assignment_id": UUID().uuidString.lowercased()])
        #expect(w.activity?.stop == nil)
        #expect(w.bus.info("worker")?.state == .running)
        try w.send("Stop", 13, ["stop_kind": "cancelled"])
        #expect(w.activity?.stop == .cancelled)
        #expect(w.activity?.notice == "Turn cancelled")
        w.bus.setState("worker", .exited)
        try w.send("UserPromptSubmit", 14)
        #expect(w.activity == nil)
    }

    @Test func measurementsAndStateShareOneSequence() throws {
        let w = Worker()
        var reports = 0
        w.bus.onRunnerTurn = { _, _ in reports += 1 }
        for invalid: Any in [true, 0, -1, 1.5, "1", NSNull()] as [Any] {
            try w.send("UserPromptSubmit", 1, ["seq": invalid])
        }
        #expect(w.bus.info("worker")?.state == .starting)
        #expect(w.activity == nil)
        try w.send("UserPromptSubmit", 1)
        let fields = ["turn": ["request_id": "sample"]]
        try w.send("RunnerTurn", 1, fields)
        try w.send("RunnerTurn", 3, fields)
        try w.send("RunnerTurn", 3, fields)
        #expect(reports == 1)
        try w.send("Stop", 2, ["stop_kind": "cancelled"])
        #expect(w.bus.info("worker")?.state == .running)
        try w.send("Stop", 4, ["stop_kind": "turn_ended"])
        #expect(w.activity?.stop == .turnEnded)
    }

    @Test func shutdownPreservesTheTurnOutcome() {
        for outcome in [DeshiActivity.Stop.cancelled, .error, .incomplete, .blocked, .turnEnded] {
            var activity = DeshiActivity()
            activity.observe("Stop", ["stop_kind": outcome.rawValue], tokens: [])
            activity.observe("Stop", ["stop_kind": "exit"], tokens: [])
            #expect(activity.stop == outcome)
        }
        var interrupted = DeshiActivity()
        interrupted.observe("Stop", ["stop_kind": "exit"], tokens: [])
        #expect(interrupted.stop == .exit)
    }

    @Test func changedPathsAreBoundedPrivateAndRelative() throws {
        let w = Worker()
        let paths = ["Sources/one", "Sources/one", "../bad", "sub/../bad", "/absolute", "a\nb", "a//b",
                     w.token, String(repeating: "a", count: 241), "C:\\bad", "a\u{202e}b"]
        try w.send("UserPromptSubmit", 1)
        try w.send("PostToolUse", 2, ["tool": "edit", "effect": "changed", "status": "changed", "paths": paths,
                                       "content": "private text"])
        #expect(w.activity?.changedPaths == ["Sources/one"])
        let info = try #require(w.bus.info("worker"))
        #expect(!String(describing: info.json).contains("Sources/one"))
        #expect(!String(describing: info.activity).contains("private text"))
        try w.send("PostToolUse", 3, ["tool": "bash", "status": "success", "effect": "unknown", "paths": ["unproven"]])
        #expect(w.activity?.changedPaths == ["Sources/one"])
        try w.send("PostToolUse", 4, ["tool": "write", "effect": "changed", "status": "changed",
                                      "paths": (1...60).map { "file-\($0)" }])
        #expect(w.activity?.changedPaths.count == 20)
        #expect(w.activity?.morePaths == true)
        try w.send("UserPromptSubmit", 5, ["run_id": UUID().uuidString.lowercased()])
        #expect(w.activity?.changedPaths == [])
    }
}

extension DeshiActivityTests {
    @Test func aReconnectedWorkerCanStartItsSequenceAgain() throws {
        let r = CompactTests().rig(.deshi)
        r.bus.setSession("worker", "same")
        r.hook("SessionStart", ["v": 1, "seq": 25, "session_id": "same", "permission_mode": "manual"])
        #expect(r.bus.info("worker")?.activity?.mode == .manual)
        try #require(r.bus.beginRunnerChange("worker", session: "same"))
        let old = r.target
        r.target = try #require(r.bus.finishRunnerChange("worker"))
        r.hook("SessionStart", ["v": 1, "seq": 1, "session_id": "same", "permission_mode": "plan"])
        #expect(r.bus.info("worker")?.activity?.mode == .plan)
        #expect(r.bus.info("worker")?.state == .idle)
        let late = try JSONSerialization.data(withJSONObject: ["hook_event_name": "PermissionRequest", "seq": 26])
        #expect(r.bus.handle(path: "/hook", token: old, body: late).status == 401)
        #expect(r.bus.info("worker")?.state == .idle)
        #expect(r.bus.sessionId("worker") == "same")
    }
}
