import Foundation
import Testing
@testable import XHSCore

/// Both the producer and consumer exercise these same files. No command, server or model is needed.
@Suite @MainActor struct DeshiHookContractTests {
    private func fixtures(_ version: String) -> URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/deshi-hooks/\(version)")
    }

    @Test(arguments: ["v0", "v1"])
    func replayLinkedWorker(_ version: String) throws {
        let dir = fixtures(version)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            .filter { $0.first?.isNumber == true && $0.hasSuffix(".json") }.sorted()
        let current = version == "v1"
        try #require(files.count == (current ? 7 : 6))
        let first = try Data(contentsOf: dir.appendingPathComponent(files[0]))
        let start = try #require(JSONSerialization.jsonObject(with: first) as? [String: Any])
        // An older harness has no assignment field even when launched by a new desktop.
        let id = current ? try #require(DeshiActivity.uuid(start["assignment_id"])) : UUID()
        let bus = Bus()
        let token = bus.add(name: "worker", kind: .deshi, assignment: id)
        for file in files {
            let bytes = try Data(contentsOf: dir.appendingPathComponent(file))
            let hook = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let name = try #require(hook["hook_event_name"] as? String)
            #expect(bus.handle(path: "/hook", token: token, body: bytes).status == 200)
            let pane = try #require(bus.info("worker"))
            if !current { #expect(pane.activity == nil) }
            switch name {
            case "SessionStart":
                #expect(pane.state == .idle)
                #expect(bus.sessionId("worker") == nil)
                if current { #expect(pane.activity?.mode == .manual) }
            case "UserPromptSubmit":
                #expect(pane.state == .running)
                #expect(bus.sessionId("worker") != nil)
                if current { #expect(pane.activity?.run != nil) }
            case "PermissionRequest":
                #expect(pane.state == .prompt)
                if current { #expect(pane.activity?.pending?.paths == ["src/main.rs"]) }
            case "PermissionResolved":
                #expect(pane.state == .prompt)
                #expect(pane.activity?.pending == nil)
                #expect(pane.activity?.decision == .once)
            case "PostToolUse":
                #expect(pane.state == .running)
                if current { #expect(pane.activity?.changedPaths == ["src/main.rs"]) }
            case "TaskProgress":
                #expect(pane.progress?.done == 1 && pane.progress?.total == 2)
            case "Stop":
                #expect(pane.state == .idle)
                if current { #expect(pane.activity?.stop == .turnEnded) }
            default: Issue.record("Unexpected fixture in the worker sequence")
            }
        }
    }

    @Test func aStandaloneSessionHasNoAssignment() throws {
        let bytes = try Data(contentsOf: fixtures("v1").appendingPathComponent("ordinary-session-start.json"))
        let bus = Bus()
        let token = bus.add(name: "ordinary", kind: .deshi)
        #expect(bus.handle(path: "/hook", token: token, body: bytes).status == 200)
        #expect(bus.info("ordinary")?.activity?.mode == .manual)
        #expect(bus.sessionId("ordinary") == nil)
    }
}
