import Foundation
import Testing
@testable import XHSCore

/// Nothing a pane waits for depends on the shared dispatch queue having a thread free.
///
/// A block given to the shared queue runs when one of the queue's threads is free. In an app with
/// much going on, or on a machine where much runs at once, they can all be taken, for seconds. The
/// bus then did not answer any pane (on Linux its replies were written by such a block), and a
/// relay's program did not start.
///
/// Each test takes every thread of the shared queue first, in a process of its own since that starves
/// whatever else runs there, and then asks, from a thread that is not one of the queue's.
///
/// Not tested here, and why: the two questions asked before a pane starts (which shell a host has,
/// whether a program lists a flag) read their answers on threads of their own too, but they are
/// async functions, and on Linux the language starts every async function on this same pool of
/// threads. With the pool taken they do not begin, whatever they do inside.
@Suite struct SharedQueueTests {
    /// Takes every thread of the shared queue for half a minute.
    static func takeTheSharedQueue() {
        let hold = DispatchSemaphore(value: 0)
        for _ in 0..<600 { DispatchQueue.global().async { _ = hold.wait(timeout: .now() + 30) } }
        Thread.sleep(forTimeInterval: 0.3)
    }

    /// What a test's bus and server are kept by while its process runs.
    @MainActor static var kept: [Any] = []

    /// A bus with two panes, served on a port of its own: the port and the first pane's token.
    static func servedBus() async -> (port: UInt16, token: String)? {
        await withCheckedContinuation { continuation in
            Task { @MainActor in
                let bus = Bus()
                let token = bus.add(name: "worker", kind: .shell, io: MockIO())
                _ = bus.add(name: "helper", kind: .shell, io: MockIO())
                guard let server = try? BusServer(port: 0, handler: { path, token, body in bus.handle(path: path, token: token, body: body) }) else {
                    return continuation.resume(returning: nil)
                }
                kept = [bus, server]
                server.start { failure in
                    continuation.resume(returning: failure == nil ? server.port.map { ($0, token) } : nil)
                }
            }
        }
    }

    /// The bus answers a pane's own `dojo` command while the shared queue is taken. The command is the
    /// real one, the tool script under the name a pane calls it by.
    @Test func theBusAnswersAPanesCommandWhenTheSharedQueueIsBusy() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appendingPathComponent("dojo-queue-\(UUID().uuidString)")
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            let tool = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("tools/dojo-mcp.py").path
            let dojo = root.appendingPathComponent("dojo").path
            try? fm.createSymbolicLink(atPath: dojo, withDestinationPath: tool)
            guard let bus = await SharedQueueTests.servedBus() else {
                fputs("the bus did not start\n", stderr)
                exit(0)
            }
            SharedQueueTests.takeTheSharedQueue()
            let path = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
            let began = Date()
            let asked = try? TestProgram.run(dojo, ["panes"], environment: ["PATH": path, "HOME": root.path, "DOJO_PORT": String(bus.port),
                                                                           "DOJO_PANE": "worker", "DOJO_TOKEN": bus.token], limit: 8)
            let seconds = Date().timeIntervalSince(began)
            if asked?.status != 0 || asked?.text.contains("helper") != true {
                fputs("dojo panes got no answer from the bus in \(Int(seconds)) s: status \(asked?.status ?? -9), \(asked?.said ?? "")\n", stderr)
            } else if seconds > 4 {
                fputs("dojo panes was answered after \(seconds) s\n", stderr)
            }
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(said.isEmpty, "\(said)")
    }

    /// A relay's program starts while the shared queue is taken.
    @Test func aRelaysProgramStartsWhenTheSharedQueueIsBusy() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            SharedQueueTests.takeTheSharedQueue()
            let answered = DispatchSemaphore(value: 0)
            let began = Date()
            Relay.run(program: "/bin/sh", words: ["-c", "echo ran"], pane: "p", timeout: 5) { _ in answered.signal() }
            if answered.wait(timeout: .now() + 4) != .success {
                fputs("the relay's program had not answered four seconds after it was asked for\n", stderr)
            } else if Date().timeIntervalSince(began) > 2 {
                fputs("the relay's program answered after \(Date().timeIntervalSince(began)) s\n", stderr)
            }
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(said.isEmpty, "\(said)")
    }
}
