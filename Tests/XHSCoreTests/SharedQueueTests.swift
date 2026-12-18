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
/// The queue is held for half a minute, and what is asked must be answered within the suite's fifteen
/// seconds for something that must happen well before it would matter: an answer in that time came
/// while the queue was still taken, which is the whole claim. How fast it came is no part of it. A
/// bound of four seconds here was once missed at 4.12 on a busy machine, by the time a tool takes to
/// start and not by anything of the bus.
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
    static func servedBusApart() async -> (port: UInt16, token: String)? {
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

    private static func askBusApart() async {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-queue-\(UUID().uuidString)")
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let tool = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tools/dojo-mcp.py").path
        let dojo = root.appendingPathComponent("dojo").path
        try? fm.createSymbolicLink(atPath: dojo, withDestinationPath: tool)
        guard let bus = await SharedQueueTests.servedBusApart() else {
            fputs("the bus did not start\n", stderr)
            return
        }
        SharedQueueTests.takeTheSharedQueue()
        let path = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"
        let began = Date()
        let asked = try? TestProgram.run(dojo, ["panes"], environment: ["PATH": path, "HOME": root.path, "DOJO_PORT": String(bus.port),
                                                                       "DOJO_PANE": "worker", "DOJO_TOKEN": bus.token],
                                         limit: wellBeforeTheProgramWouldEnd)
        let seconds = Date().timeIntervalSince(began)
        if asked?.status != 0 || asked?.text.contains("helper") != true {
            fputs("dojo panes got no answer from the bus in \(Int(seconds)) s: status \(asked?.status ?? -9), \(asked?.said ?? "")\n", stderr)
        }
    }

    /// The bus answers a pane's own `dojo` command while the shared queue is taken. The command is the
    /// real one, the tool script under the name a pane calls it by.
    @Test func theBusAnswersAPanesCommandWhenTheSharedQueueIsBusy() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            await SharedQueueTests.askBusApart()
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
            Relay.run(program: "/bin/sh", words: ["-c", "echo ran"], pane: "p", timeout: 20) { _ in answered.signal() }
            if answered.wait(timeout: .now() + wellBeforeTheProgramWouldEnd) != .success {
                fputs("the relay's program had not answered \(Int(wellBeforeTheProgramWouldEnd)) seconds after it was asked for\n", stderr)
            }
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(said.isEmpty, "\(said)")
    }

    /// The product's sources use the shared queue only where this list says so, with the reason.
    ///
    /// The shared queue's threads are also the ones the language runs async functions on, on Linux. They
    /// are taken only when code of ours waits on one of them: for a program to end, for a pipe to be
    /// read, for a socket to take an answer. So nothing in the product may hand such work to the shared
    /// queue, under any of its names: the plain one, a quality-of-service class of it, or the call that
    /// spreads a loop over it. What may stay is listed here, a file and how many uses, each with why
    /// nothing a pane waits for is behind it. A new use fails this test until it is moved to a thread of
    /// its own or added here with its reason.
    @Test func theProductUsesTheSharedQueueOnlyWhereThisListSaysSo() throws {
        let allowed: [String: (uses: Int, why: String)] = [
            "XHSCore/Bus.swift": (1, "the read of the plan's claims for the labels on panes: nothing waits for it, one read at a time"),
            "XHSApp/ToolInstall.swift": (1, "the install of the tools at the Mac app's start: once, and nothing waits for it"),
            "XHSLinux/ToolInstall.swift": (1, "the install of the tools at the Ubuntu app's start: once, and nothing waits for it"),
        ]
        // put together here so that this file does not hold the names it looks for
        let names = ["DispatchQueue" + ".global", "DispatchQueue" + ".concurrentPerform", "dispatch_get_global" + "_queue"]
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        var found: [String: [Int]] = [:]
        let walker = try #require(FileManager.default.enumerator(atPath: sources.path))
        for case let file as String in walker where file.hasSuffix(".swift") || file.hasSuffix(".c") || file.hasSuffix(".m") || file.hasSuffix(".h") {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let code = line.components(separatedBy: "//").first ?? ""
                if names.contains(where: code.contains) { found[file, default: []].append(number + 1) }
            }
        }
        for (file, lines) in found.sorted(by: { $0.key < $1.key }) {
            let may = allowed[file]?.uses ?? 0
            #expect(lines.count <= may, "\(file) uses the shared queue at line \(lines.map(String.init).joined(separator: ", ")); \(may) such use is listed for it. Give the work a thread of its own, or list it here with why nothing a pane waits for is behind it.")
        }
        // and the list holds nothing that is no longer there
        for (file, entry) in allowed {
            #expect(found[file]?.count == entry.uses, "\(file) is listed with \(entry.uses) use of the shared queue (\(entry.why)) and has \(found[file]?.count ?? 0)")
        }
    }
}
