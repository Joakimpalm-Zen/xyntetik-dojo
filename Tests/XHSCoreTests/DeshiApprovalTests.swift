import Foundation
import Testing
@testable import XHSCore

@MainActor @Suite struct DeshiApprovalTests {
    private let run = UUID(), id = UUID()
    private let marker = "example-prompt-marker"
    private func offer(_ command: String, _ extra: [String: Any] = [:]) throws -> Data {
        var message: [String: Any] = ["v": 1, "type": "offer", "approval_id": id.uuidString.lowercased(),
                                      "run_id": run.uuidString.lowercased(), "tool": "bash",
                                      "choices": ["allow_once", "deny"], "preview": ["kind": "command", "text": command]]
        message.merge(extra) { _, rhs in rhs }
        return try JSONSerialization.data(withJSONObject: message) + Data([10])
    }

    @Test func onlyCompleteSafePreviewsAndSingleUseDecisions() throws {
        let data = try offer("echo ok")
        let card = try #require(DeshiApproval.decode(data, tokens: []))
        #expect(card.preview == "echo ok")
        #expect(card.heading.contains("1 line"))
        let four = try offer("one\ntwo\nthree\nfour")
        #expect(DeshiApproval.decode(four, tokens: [])?.heading.contains("4 lines") == true)
        for text in ["one\n\nlast", "one\n \t \nlast", "one\ntwo\nthree\nfour\nfive", "one\n"] {
            let line = try offer(text)
            #expect(DeshiApproval.decode(line, tokens: []) == nil)
        }
        for scalar in [0xad, 0x600, 0x605, 0xe0001, 0xe0020, 0xe007f, 0x1d173, 0x1d17a, 0x3164, 0x115f, 0x1160, 0xffa0, 0x34f] {
            let line = try offer("echo a" + String(Unicode.Scalar(scalar)!) + "b")
            #expect(DeshiApproval.decode(line, tokens: []) == nil)
        }
        #expect(card.request == id && card.run == run)
        for invalid in [try offer(""), try offer("a\u{202e}b"), try offer("a\u{1b}b"), try offer("echo " + marker),
                        try offer(String(repeating: "a", count: 4097)), try offer("x", ["v": true]),
                        try offer("x", ["choices": ["allow_session", "deny"]]), try offer("x", ["tool": "read"]),
                        try offer("x", ["truncated": true]), data + data, Data(data.dropLast())] {
            #expect(DeshiApproval.decode(invalid, tokens: [marker]) == nil)
        }
    }

    private func connected(to path: String) throws -> Int32 {
        let fd = socket(AF_UNIX, ApprovalSocket.stream, 0)
        try #require(fd >= 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let rc = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        if rc != 0 { close(fd) }
        try #require(rc == 0)
        return fd
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(3)
        while !condition() && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(5)) }
        try #require(condition())
    }

    @Test func aSocketChecksItsPeerTracksEOFAndCleansUp() async {
        await #expect(processExitsWith: .success) { try await DeshiApprovalTests().aSocketChecksItsPeerTracksEOFAndCleansUpApart() }
    }

    private func aSocketChecksItsPeerTracksEOFAndCleansUpApart() async throws {
        var expected = getpid() + 1
        var offerID: UUID?
        let listener = try #require(ApprovalSocket(pid: { expected }) { bytes in
            guard let bytes else { offerID = nil; return nil }
            let card = DeshiApproval.decode(bytes, tokens: [])
            offerID = card?.id
            return card
        })
        let folder = (listener.path as NSString).deletingLastPathComponent
        let attrs = try FileManager.default.attributesOfItem(atPath: folder)
        #expect((attrs[.posixPermissions] as? Int) == 0o700)
        let data = try offer("echo ok")
        let other = try connected(to: listener.path)
        defer { close(other) }
        #expect(data.withUnsafeBytes { write(other, $0.baseAddress, $0.count) } == data.count)
        var buffer = [UInt8](repeating: 0, count: 1024)
        try await waitFor { recv(other, &buffer, 1024, Int32(MSG_DONTWAIT)) == 0 || errno == ECONNRESET }
        #expect(offerID == nil)
        expected = getpid()
        let first = try connected(to: listener.path)
        #expect(data.withUnsafeBytes { write(first, $0.baseAddress, $0.count) } == data.count)
        try await waitFor { offerID != nil }
        let old = try #require(offerID)
        close(first)
        try await waitFor { offerID == nil }
        let second = try connected(to: listener.path)
        defer { close(second) }
        #expect(data.withUnsafeBytes { write(second, $0.baseAddress, $0.count) } == data.count)
        try await waitFor { offerID != nil }
        #expect(!listener.answer(old, .once))
        let current = try #require(offerID)
        #expect(listener.answer(current, .deny))
        #expect(!listener.answer(current, .once))
        let n = recv(second, &buffer, 1024, Int32(MSG_DONTWAIT))
        try #require(n > 0)
        let message = try #require(JSONSerialization.jsonObject(with: Data(buffer.prefix(n))) as? [String: Any])
        #expect(message["approval_id"] as? String == id.uuidString.lowercased())
        #expect(message["decision"] as? String == "deny")
        listener.stop()
        #expect(!FileManager.default.fileExists(atPath: folder))
    }

    private func local(_ bus: Bus, token: String, unattended: Bool = false) -> [String: String] {
        let plan = Launcher.plan(kind: .deshi, paneName: "worker", host: nil, port: 1, token: token,
                                 runnerModel: nil, loginShell: "/bin/sh", unattended: unattended)
        return bus.launchEnvironment(plan, from: ["DOJO_DECIDE_SOCKET": "/untrusted"], pid: { getpid() })
    }

    @Test func onlyTheDesktopCanAnswerTheMatchingRequest() async {
        await #expect(processExitsWith: .success) { try await DeshiApprovalTests().onlyTheDesktopCanAnswerTheMatchingRequestApart() }
    }

    private func onlyTheDesktopCanAnswerTheMatchingRequestApart() async throws {
        let bus = Bus()
        let token = bus.add(name: "worker", kind: .deshi)
        let path = try #require(local(bus, token: token)["DOJO_DECIDE_SOCKET"])
        defer { bus.remove("worker") }
        var sequence = 0
        func hook(_ name: String, _ extra: [String: Any] = [:]) throws {
            sequence += 1
            var event: [String: Any] = ["hook_event_name": name, "seq": sequence, "v": 1,
                                        "approval_id": id.uuidString.lowercased(), "tool": "bash",
                                        "run_id": run.uuidString.lowercased()]
            event.merge(extra) { _, rhs in rhs }
            #expect(bus.handle(path: "/hook", token: token, body: try JSONSerialization.data(withJSONObject: event)).status == 200)
        }
        try hook("UserPromptSubmit")
        let fd = try connected(to: path)
        defer { close(fd) }
        let line = try offer("echo " + marker)
        #expect(line.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == line.count)
        try await Task.sleep(for: .milliseconds(50))
        #expect(bus.approval("worker") == nil)
        try hook("PermissionRequest")
        try await waitFor { bus.approval("worker") != nil }
        let card = try #require(bus.approval("worker"))
        #expect(card.preview.contains(marker))
        for route in ["/panes", "/state", "/approval", "/decide"] {
            let body = try JSONSerialization.data(withJSONObject: ["pane": "worker", "decision": "allow_once",
                                                                  "approval_id": id.uuidString.lowercased()])
            let (status, data) = bus.handle(path: route, token: token, body: body)
            if route == "/approval" || route == "/decide" { #expect(status != 200) }
            #expect(!String(decoding: data, as: UTF8.self).contains(marker))
        }
        try hook("PermissionResolved", ["by": "desktop", "decision": "allow_once"])
        #expect(bus.info("worker")?.state == .prompt)
        #expect(!bus.decide("worker", card: UUID(), choice: .once))
        #expect(bus.decide("worker", card: card.id, choice: .once))
        #expect(!bus.decide("worker", card: card.id, choice: .once))
        #expect(bus.approval("worker") == nil && bus.info("worker")?.state == .prompt)
        try hook("PermissionResolved", ["by": "desktop", "decision": "allow_once"])
        #expect(bus.info("worker")?.state == .running)
        #expect(bus.info("worker")?.activity?.decision == .once)
    }

    @Test func aTerminalAnswerOrExitWithdrawsTheCard() async {
        await #expect(processExitsWith: .success) { try await DeshiApprovalTests().aTerminalAnswerOrExitWithdrawsTheCardApart() }
    }

    private func aTerminalAnswerOrExitWithdrawsTheCardApart() async throws {
        for end in ["PermissionResolved", "PostToolUse", "Stop", "exit", "session"] {
            let bus = Bus()
            let token = bus.add(name: "worker", kind: .deshi)
            let path = try #require(local(bus, token: token)["DOJO_DECIDE_SOCKET"])
            defer { bus.remove("worker") }
            let fd = try connected(to: path)
            defer { close(fd) }
            for (index, event) in ["UserPromptSubmit", "PermissionRequest", end].enumerated() {
                if index == 2 {
                    let bytes = try offer("echo hello")
                    #expect(bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) } == bytes.count)
                    try await waitFor { bus.approval("worker") != nil }
                    if end == "exit" { bus.setState("worker", .exited); break }
                    if end == "session" { bus.setSession("worker", "other"); break }
                }
                let body: [String: Any] = ["v": 1, "seq": index + 1, "hook_event_name": event,
                                           "run_id": run.uuidString.lowercased(), "approval_id": id.uuidString.lowercased(),
                                           "tool": "bash", "by": "terminal", "decision": "deny"]
                _ = bus.handle(path: "/hook", token: token, body: try JSONSerialization.data(withJSONObject: body))
            }
            #expect(bus.approval("worker") == nil)
            var byte: UInt8 = 0
            try await waitFor { recv(fd, &byte, 1, Int32(MSG_DONTWAIT)) == 0 }
        }
    }

    @Test func launchNeverInheritsOrForwardsAnApprovalSocket() {
        let bus = Bus()
        let key = "DOJO_DECIDE_SOCKET"
        #expect(Launcher.paneEnvironment(from: [key: "x"], adding: [:])[key] == nil)
        for (kind, host) in [(HarnessKind.pi, ""), (.deshi, "remote"), (.deshi, "")] {
            let token = bus.add(name: "worker", kind: kind, host: host)
            #expect(local(bus, token: token, unattended: host.isEmpty && kind == .deshi)[key] == nil)
            bus.remove("worker")
        }
    }
}
