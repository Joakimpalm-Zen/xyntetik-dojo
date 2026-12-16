import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import XHSCore

/// D72: the app stops its server while a relayed program still runs (a quit in the middle of `dojo relay`).
/// The request's connection is then one the server answers later, and stopping must end it like the rest.
@Suite struct D72ServerStopTests {
    @MainActor final class Held { var reply: (@MainActor (Int, Data) -> Void)? }

    @Test func stoppingWithARequestStillOpenEndsItsConnection() async {
        await #expect(processExitsWith: .success) { try await D72ServerStopTests().stoppingWithARequestStillOpenEndsItsConnectionApart() }
    }

    /// Run in a process of its own, by the test above.
    @MainActor func stoppingWithARequestStillOpenEndsItsConnectionApart() async throws {
        let held = Held()
        var server: BusServer? = try BusServer(port: 0) { _, _, _ in (200, Data("{}".utf8)) }
        server?.deferred = { _, _, _, reply in held.reply = reply; return true }
        let started: Error? = await withCheckedContinuation { c in server?.start { c.resume(returning: $0) } }
        #expect(started == nil)
        let port = try #require(server?.port)

        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/relay")!)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        request.timeoutInterval = 60
        let call = Task { try? await URLSession.shared.data(for: request) }
        for _ in 0..<200 where held.reply == nil { try await Task.sleep(nanoseconds: 10_000_000) }
        #expect(held.reply != nil, "the request reached the server")

        server?.stop()
        server = nil
        // The client hears the end from the stop, not at its own timeout, which is a minute. No tighter
        // than half of that: the main queue is every test's, and a hosted runner's can be held for seconds.
        let began = Date()
        let answer = await call.value
        #expect(answer == nil, "no answer: the connection was closed")
        #expect(Date().timeIntervalSince(began) < 30, "closed by the stop")
        // The program ends later and answers into a server that is gone: nothing happens, nothing crashes.
        held.reply?(200, Data("{}".utf8))
        held.reply = nil
        try await Task.sleep(nanoseconds: 200_000_000)
    }
}
