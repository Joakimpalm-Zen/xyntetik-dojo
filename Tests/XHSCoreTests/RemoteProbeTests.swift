import Foundation
import Testing
@testable import XHSCore

@Suite struct RemoteProbeTests {
    final class Count: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.withLock { count } }
        func add() { lock.withLock { count += 1 } }
    }

    /// Before a remote pane starts, its host's shell is asked for over ssh. On macOS `waitUntilExit` on another
    /// thread than `run()` misses the program's end now and then and never returns: the pane then never started.
    /// With a program that ends at once, the old way stopped after some tens to some thousands of them.
    @Test func everyProbeComesBack() async {
        let ended = Count(), probes = 3000
        let work = Task.detached {
            for _ in 0..<probes where !Task.isCancelled {
                _ = await Launcher.probeRemoteShell(host: "box", ssh: "/usr/bin/true")
                ended.add()
            }
        }
        var last = -1
        while ended.value < probes, ended.value != last {
            last = ended.value
            for _ in 0..<100 where ended.value < probes { try? await Task.sleep(nanoseconds: 100_000_000) }
        }
        work.cancel()
        #expect(ended.value == probes, "a probe did not come back within ten seconds, after \(ended.value) that did")
    }

    private func standIn(_ body: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ssh-\(UUID().uuidString)")
        try writeScript(file, body)
        return file.path
    }

    /// A host that takes the connection and never answers: the pane goes on with the reason, and ssh is ended.
    @Test func aSilentHostIsGivenUpOn() async throws {
        let pid = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ssh-pid-\(UUID().uuidString)").path
        let ssh = try standIn("echo $$ > '\(pid)'; exec sleep 60")
        defer { for path in [ssh, pid] { try? FileManager.default.removeItem(atPath: path) } }
        let began = Date()
        let answer = await Launcher.probeRemoteShell(host: "box", ssh: ssh, timeout: 1)
        #expect(Date().timeIntervalSince(began) < 10)
        #expect(answer.shell == .posix)
        #expect(answer.note?.contains("no answer in 1 seconds") == true, "\(answer.note ?? "no note")")
        let started = try #require(pid_t(try String(contentsOfFile: pid, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        for _ in 0..<100 where kill(started, 0) == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        #expect(kill(started, 0) != 0, "ssh is still running")
    }

    /// What the host and ssh say still reaches the pane as before.
    @Test func anAnswerAndARefusalAreReadAsTheyWere() async throws {
        let refused = try standIn("echo 'Host key verification failed.' >&2; exit 255"), posix = try standIn("echo posix")
        defer { for path in [refused, posix] { try? FileManager.default.removeItem(atPath: path) } }
        let no = await Launcher.probeRemoteShell(host: "box", ssh: refused)
        #expect(no.shell == .posix && no.note?.contains("(Host key verification failed.)") == true, "\(no.note ?? "no note")")
        let yes = await Launcher.probeRemoteShell(host: "box", ssh: posix)
        #expect(yes.shell == .posix && yes.note == nil)
        let none = await Launcher.probeRemoteShell(host: "box", ssh: "/nowhere/ssh")
        #expect(none.shell == .posix && none.note != nil)
    }
}
