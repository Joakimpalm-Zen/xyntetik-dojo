import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import XHSCore

@Suite struct HTTPParseTests {
    @Test func parsesARequestWithBody() {
        let raw = Data("POST /send HTTP/1.1\r\nHost: x\r\nX-Dojo-Token: abc\r\nContent-Length: 2\r\n\r\n{}".utf8)
        guard case .complete(let r) = HTTPRequest.parse(raw) else { Issue.record("not parsed"); return }
        #expect(r.method == "POST")
        #expect(r.path == "/send")
        #expect(r.headers["x-dojo-token"] == "abc")
        #expect(r.body == Data("{}".utf8))
    }

    @Test func waitsForTheWholeBody() {
        #expect(HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: 5\r\n\r\n{}".utf8)) == .incomplete)
        #expect(HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Le".utf8)) == .incomplete)
    }

    @Test func rejectsGarbage() {
        #expect(HTTPRequest.parse(Data("hello\r\n\r\n".utf8)) == .invalid)
        #expect(HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: -1\r\n\r\n".utf8)) == .invalid)
        #expect(HTTPRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: 99999999\r\n\r\n".utf8)) == .invalid)
        #expect(HTTPRequest.parse(Data(repeating: 65, count: HTTPRequest.maxHeaderBytes + 1)) == .invalid)
    }

    @Test func theHeaderLimitAlsoAppliesWhenTheTerminatorIsPresent() {
        let prefix = Data("POST /send HTTP/1.1\r\nX-Pad: ".utf8)
        let suffix = Data("\r\nContent-Length: 2\r\n\r\n".utf8)
        let padding = HTTPRequest.maxHeaderBytes + 8 - prefix.count - suffix.count
        let header = prefix + Data(repeating: 65, count: padding) + suffix
        #expect(header.count == HTTPRequest.maxHeaderBytes + 8)
        // A TCP receive boundary must not turn a rejected header into an accepted request.
        #expect(HTTPRequest.parse(header.dropLast(4)) == .invalid)
        #expect(HTTPRequest.parse(header + Data("{}".utf8)) == .invalid)
    }

    @Test func aHeaderAtTheLimitCanStillCarryALargerBody() throws {
        let payload = Data(repeating: 65, count: HTTPRequest.maxHeaderBytes * 2)
        let prefix = Data("POST /send HTTP/1.1\r\nX-Pad: ".utf8)
        let suffix = Data("\r\nContent-Length: \(payload.count)\r\n\r\n".utf8)
        let header = prefix + Data(repeating: 65, count: HTTPRequest.maxHeaderBytes - prefix.count - suffix.count) + suffix
        guard case .complete(let request) = HTTPRequest.parse(header + payload) else {
            Issue.record("valid header and body were rejected")
            return
        }
        #expect(request.body == payload)
    }

    @Test func conflictingOrInvalidEarlierContentLengthsAreRejected() {
        let lengths = [("1", "2"), ("2", "1"), ("bad", "2"), ("-1", "2"),
                       (String(HTTPRequest.maxBodyBytes + 1), "2")]
        for (first, last) in lengths {
            let raw = Data("POST /send HTTP/1.1\r\nContent-Length: \(first)\r\ncOnTeNt-LeNgTh: \(last)\r\n\r\n{}".utf8)
            #expect(HTTPRequest.parse(raw) == .invalid, "conflicting lengths: \(first), \(last)")
        }
    }

    @Test func equalRepeatedContentLengthsPreserveTheBody() {
        for (first, last) in [("2", "2"), ("02", "2"), ("2", "02")] {
            let raw = Data("POST /send HTTP/1.1\r\nContent-Length: \(first)\r\nContent-Length: \(last)\r\n\r\n{}".utf8)
            guard case .complete(let request) = HTTPRequest.parse(raw) else {
                Issue.record("equal lengths were rejected")
                continue
            }
            #expect(request.body == Data("{}".utf8))
        }
    }

    @Test func responseHasLengthAndClose() {
        let text = String(decoding: HTTPRequest.response(status: 401, body: Data("{}".utf8)), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 401 Unauthorized\r\n"))
        #expect(text.contains("Content-Length: 2\r\n"))
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.hasSuffix("\r\n\r\n{}"))
    }
}

@MainActor
@Suite struct BusServerTests {
    #if os(Linux)
    // The Linux listener reports a busy port on the next main queue turn.
    // The Mac listener allows local endpoint reuse.
    @Test func stoppingTheWindowCancelsItsPortRetry() async {
        await #expect(processExitsWith: .success) { try await BusServerTests().stoppingTheWindowCancelsItsPortRetryApart() }
    }

    func stoppingTheWindowCancelsItsPortRetryApart() async throws {
        let holder = try BusServer(port: 0) { _, _, _ in (200, Data()) }
        defer { holder.stop() }
        let error = await withCheckedContinuation { c in holder.start { c.resume(returning: $0) } }
        try #require(error == nil)
        let port = try #require(holder.port)
        let server = DesktopBus()
        var answered = false
        server.start(bus: Bus(), port: Int(port), paths: StatePaths(root: fixtureDirectory)) { _ in answered = true }
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        try #require(!server.active && !answered)
        server.stop()
        holder.stop()
        // Once the port is free, a forgotten retry would start a new listener after half a second.
        await withCheckedContinuation { c in DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { c.resume() } }
        #expect(!server.active && !answered)
    }
    #endif

    @Test func servesTheBusOverLoopbackHTTP() async {
        await #expect(processExitsWith: .success) { try await BusServerTests().servesTheBusOverLoopbackHTTPApart() }
    }

    /// Run in a process of its own, by the test above.
    func servesTheBusOverLoopbackHTTPApart() async throws {
        let bus = Bus()
        bus.submitDelay = 0
        let io = MockIO()
        let token = bus.add(name: "claude-1", kind: .claude, io: io)
        let paths = StatePaths(root: fixtureDirectory)
        let server = DesktopBus()
        let problem: String? = await withCheckedContinuation { continuation in
            server.start(bus: bus, port: 0, paths: paths) { continuation.resume(returning: $0) }
        }
        #expect(problem == nil)
        #expect(server.active)
        #expect(bus.relayConfig == paths.relayFile)
        defer { server.stop() }
        let port = try #require(server.listener?.port)

        func post(_ op: String, _ args: [String: Any], token: String?) async throws -> (Int, [String: Any]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/\(op)")!)
            request.httpMethod = "POST"
            request.httpBody = body(args)
            if let token { request.setValue(token, forHTTPHeaderField: "X-Dojo-Token") }
            let (data, response) = try await URLSession.shared.data(for: request)
            return ((response as! HTTPURLResponse).statusCode, json(data))
        }

        let (status, panes) = try await post("panes", [:], token: token)
        #expect(status == 200)
        #expect(panes["you"] as? String == "claude-1")
        #expect(try await post("panes", [:], token: nil).0 == 401)

        let hookStatus = try await post("hook", ["hook_event_name": "SessionStart"], token: token).0
        #expect(hookStatus == 200)
        #expect(bus.info("claude-1")?.state == .idle)

        let (sendStatus, sent) = try await post("send", ["pane": "claude-1", "text": "note to self"], token: token)
        #expect(sendStatus == 200)
        #expect(sent["delivered"] as? Bool == true)
        #expect(io.typed == "[from: claude-1] note to self\r")
        server.stop()
        #expect(!server.active)
    }
}
