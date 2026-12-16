#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import XHSCore

/// D72: a program that connects to the bus and never sends a whole request held its connection for good.
/// Each one is a descriptor of the app's; enough of them and the bus takes no more connections.
@Suite struct D72RequestDeadlineTests {
    /// A connected socket to the loopback port, with a receive timeout so a test cannot hang on it. The
    /// timeout is long, and no test here asks how soon: the server's deadline runs on the main queue, which
    /// every test in the run shares, and on a hosted Mac runner another test held it for seconds (a test
    /// whose own waits end after four seconds took 8.6). What is asked is that the server closes the
    /// connection, where before the fix the client's own timeout did.
    private func connect(_ port: UInt16) throws -> Int32 {
        #if canImport(Darwin)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        try #require(fd >= 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        let done = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Foundation.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        try #require(done == 0)
        var wait = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        return fd
    }

    /// What the socket gives until the other side closes it or the receive timeout passes: the bytes, and
    /// whether it was closed.
    private func readToEnd(_ fd: Int32) async -> (text: String, closed: Bool) {
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                var all = [UInt8](), chunk = [UInt8](repeating: 0, count: 4096)
                while true {
                    let n = read(fd, &chunk, chunk.count)
                    if n > 0 { all.append(contentsOf: chunk[0..<n]); continue }
                    c.resume(returning: (String(decoding: all, as: UTF8.self), n == 0))
                    return
                }
            }
        }
    }

    @MainActor private func serverApart() async throws -> BusServer {
        let server = try BusServer(port: 0) { _, _, _ in (200, Data("{}".utf8)) }
        server.requestDeadline = 0.5
        let started: Error? = await withCheckedContinuation { c in server.start { c.resume(returning: $0) } }
        #expect(started == nil)
        return server
    }

    @Test func aConnectionThatSendsNothingIsClosedAfterTheDeadline() async {
        await #expect(processExitsWith: .success) { try await D72RequestDeadlineTests().aConnectionThatSendsNothingIsClosedAfterTheDeadlineApart() }
    }

    /// Run in a process of its own, by the test above.
    @MainActor func aConnectionThatSendsNothingIsClosedAfterTheDeadlineApart() async throws {
        let server = try await serverApart()
        defer { server.stop() }
        let fd = try connect(try #require(server.port))
        defer { close(fd) }
        let got = await readToEnd(fd)
        #expect(got.closed, "closed by the server, not left to the client's own timeout")
        #expect(got.text.isEmpty)
    }

    @Test func halfARequestIsClosedAfterTheDeadlineToo() async {
        await #expect(processExitsWith: .success) { try await D72RequestDeadlineTests().halfARequestIsClosedAfterTheDeadlineTooApart() }
    }

    /// Run in a process of its own, by the test above.
    @MainActor func halfARequestIsClosedAfterTheDeadlineTooApart() async throws {
        let server = try await serverApart()
        defer { server.stop() }
        let fd = try connect(try #require(server.port))
        defer { close(fd) }
        let half = Array("POST /panes HTTP/1.1\r\nContent-Length: 10\r\n\r\n{".utf8)
        _ = half.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let got = await readToEnd(fd)
        #expect(got.closed)
    }

    /// MUST KEEP: a whole request is answered, however long its answer takes to come (a relayed program).
    @Test func aWholeRequestIsAnsweredAfterTheDeadline() async {
        await #expect(processExitsWith: .success) { try await D72RequestDeadlineTests().aWholeRequestIsAnsweredAfterTheDeadlineApart() }
    }

    /// Run in a process of its own, by the test above.
    @MainActor func aWholeRequestIsAnsweredAfterTheDeadlineApart() async throws {
        let server = try await serverApart()
        defer { server.stop() }
        server.deferred = { _, _, _, reply in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { MainActor.assumeIsolated { reply(200, Data(#"{"late":true}"#.utf8)) } }
            return true
        }
        let fd = try connect(try #require(server.port))
        defer { close(fd) }
        let whole = Array("POST /relay HTTP/1.1\r\nContent-Length: 2\r\n\r\n{}".utf8)
        _ = whole.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let got = await readToEnd(fd)
        #expect(got.text.hasPrefix("HTTP/1.1 200"))
        #expect(got.text.hasSuffix(#"{"late":true}"#))
    }
}
