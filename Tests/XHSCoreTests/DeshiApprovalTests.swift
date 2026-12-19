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

    @Test func aSocketChecksItsPeerTracksEOFAndCleansUp() async throws {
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
}
