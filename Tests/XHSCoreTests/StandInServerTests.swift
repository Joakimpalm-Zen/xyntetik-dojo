import Foundation
import Testing
@testable import XHSCore

/// The stand-in model server of the suite checks never outlives the check that started it.
///
/// It once did, every time: it was started with Foundation's `Process` from a thread of the test
/// process on which nearly every signal is blocked, the program inherited that, and the "terminate"
/// that was to end it sent a signal the program never took. Seventy-five of them were found on one
/// machine hours later. The launcher starts a program with no signal blocked and ends it with one that
/// cannot be, so a check that stops its server has it gone. What that left open was a test process
/// that itself dies or is stopped before it can stop anything: the server runs in a session of its own
/// and would have gone on. So the server also watches for the process that started it, and ends when
/// that one is gone.
@Suite struct StandInServerTests {
    static let path = "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin"

    private func folder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-standin-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Whether the program is gone within the suite's fifteen seconds, which is no measure of speed: no
    /// process, or one that only waits to be reaped.
    private func gone(_ pid: pid_t) async -> Bool {
        for _ in 0..<300 {
            if kill(pid, 0) != 0 { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return false
    }

    struct Failed: Error {}

    @Test func itIsGoneAfterACheckThatPasses() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let pid: pid_t = try await {
            let model = try await SuitePrograms.startModelServer(in: root, path: Self.path)
            defer { model.server.stop() }
            #expect(model.port > 0 && kill(model.server.pid, 0) == 0)
            return model.server.pid
        }()
        #expect(await gone(pid))
    }

    @Test func itIsGoneAfterACheckThatFails() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        nonisolated(unsafe) var pid: pid_t = 0
        func check() async throws {
            let model = try await SuitePrograms.startModelServer(in: root, path: Self.path)
            defer { model.server.stop() }
            pid = model.server.pid
            // what a failed requirement does: the check is left at once
            throw Failed()
        }
        await #expect(throws: Failed.self) { try await check() }
        #expect(pid > 0)
        #expect(await gone(pid))
    }

    @Test func itIsGoneAfterACheckWhoseProgramHitItsTimeLimit() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let pid: pid_t = try await {
            let model = try await SuitePrograms.startModelServer(in: root, path: Self.path)
            defer { model.server.stop() }
            let stuck = try await SuitePrograms.run("/bin/sleep", ["20"], ["PATH": "/usr/bin:/bin"], limit: 1)
            #expect(stuck.err.contains("was stopped"), "\(stuck.all)")
            return model.server.pid
        }()
        #expect(await gone(pid))
    }

    /// The test process ends without stopping its server: it crashed, or whoever ran it stopped it.
    /// In a process of its own, which starts the server, says its number and ends at once.
    @Test func itIsGoneWhenTheProcessThatStartedItEndsWithoutStoppingIt() async throws {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-standin-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard let model = try? await SuitePrograms.startModelServer(in: root, path: StandInServerTests.path) else {
                fputs("did not start\n", stderr)
                exit(0)
            }
            fputs("server \(model.server.pid) folder \(root.path)\n", stderr)
            // no stop: this process is simply over
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self).split(separator: " ").map(String.init)
        let pid = said.count >= 4 && said[0] == "server" ? pid_t(said[1]) : nil
        if said.count >= 4 { try? FileManager.default.removeItem(atPath: said[3].trimmingCharacters(in: .whitespacesAndNewlines)) }
        let server = try #require(pid, "the process that was to start the server said: \(said.joined(separator: " "))")
        let left = !(await gone(server))
        // not left behind by this test either, whatever it found
        if left { kill(server, SIGKILL) }
        #expect(!left, "the stand-in server was still running fifteen seconds after the process that started it had ended")
    }
}
