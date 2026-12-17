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

    /// A program that was started with a time limit keeps none of its files open once it has answered.
    /// The limit was a block on a queue that held the program until the time ran out, also when the
    /// program had ended at once: each probe kept its two pipes for twenty seconds, each look at the
    /// plan's claims and each question to a login shell one pipe for five. Three thousand probes in two
    /// seconds were six thousand open files in one process. In a process of its own, so that no other
    /// test's files are counted.
    @Test func aProgramThatHasAnsweredKeepsNoFileOpen() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            func open() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1 }
            func settled(from before: Int) async -> Int {
                // the thread that read the last program may still be letting it go
                var now = open()
                for _ in 0..<100 where now > before + 4 {
                    try? await Task.sleep(nanoseconds: 20_000_000)
                    now = open()
                }
                return now
            }
            // once each first: the queues and threads these use open files of their own
            _ = await Launcher.probeRemoteShell(host: "box", ssh: "/usr/bin/true")
            _ = await Launcher.helpLists("x", command: "true", loginShell: "/bin/sh")
            _ = ClaimLabels.read("/usr/bin/true", environment: [:])
            var before = await settled(from: 0)
            before = open()
            for _ in 0..<60 { _ = await Launcher.probeRemoteShell(host: "box", ssh: "/usr/bin/true") }
            let afterProbes = await settled(from: before)
            for _ in 0..<60 { _ = await Launcher.helpLists("x", command: "true", loginShell: "/bin/sh") }
            let afterShells = await settled(from: before)
            for _ in 0..<60 { _ = ClaimLabels.read("/usr/bin/true", environment: [:]) }
            let afterClaims = await settled(from: before)
            guard afterProbes <= before + 4, afterShells <= before + 4, afterClaims <= before + 4 else {
                // Said, and the status left at 0: a failed exit test gives its caller nothing to read.
                fputs("open files: \(before) before, \(afterProbes) after 60 probes, \(afterShells) after 60 questions to a shell, \(afterClaims) after 60 looks at the claims\n", stderr)
                exit(0)
            }
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(said.isEmpty, "\(said)")
    }

    /// The limit still ends a program that nobody holds any more. The limit itself does not hold the
    /// program; while the program runs, the thread that waits for its end does: it is started with the
    /// program and keeps it until the program has ended. So a caller that lets go at once, without
    /// reading and without waiting, still has its program ended when the time is up, and no program is
    /// left running with nobody to end it.
    @Test func theLimitEndsAProgramNobodyHolds() async throws {
        func startAndLetGo() throws -> pid_t {
            let child = try Launcher.Detached(spawning: "/bin/sleep", ["30"])
            child.ifStillThere(after: 0.5) { $0.stop() }
            return child.pid
        }
        let sleeper = try startAndLetGo()
        #expect(kill(sleeper, 0) == 0, "the sleeper runs")
        var gone = false
        for _ in 0..<200 where !gone {
            try await Task.sleep(nanoseconds: 50_000_000)
            gone = kill(sleeper, 0) != 0
        }
        #expect(gone, "the sleeper was still there ten seconds after a limit of half a second")
    }

    /// The limit keeps its time when the shared queues are all taken. It was a block on a shared queue,
    /// which runs when a thread of that queue is free: with the queue's threads all busy, as on a
    /// machine where much runs at once, a limit of half a second acted after a quarter of a minute, and a
    /// host that never answers could hold a pane back far past its twenty seconds. In a process of its
    /// own, since the test takes every thread of the shared queue.
    @Test func theLimitKeepsItsTimeWhenTheSharedQueuesAreBusy() async {
        let result = await #expect(processExitsWith: .success, observing: [\.standardErrorContent]) {
            let hold = DispatchSemaphore(value: 0)
            for _ in 0..<600 { DispatchQueue.global().async { _ = hold.wait(timeout: .now() + 20) } }
            Thread.sleep(forTimeInterval: 0.3)
            guard let child = try? Launcher.Detached(spawning: "/bin/sleep", ["30"]) else {
                fputs("the sleeper did not start\n", stderr)
                exit(0)
            }
            let sleeper = child.pid
            child.ifStillThere(after: 0.5) { $0.stop() }
            let began = Date()
            // the suite's bound, well before the sleeper's own end at thirty seconds: not a measure of speed
            while kill(sleeper, 0) == 0, Date().timeIntervalSince(began) < wellBeforeTheProgramWouldEnd { Thread.sleep(forTimeInterval: 0.05) }
            if kill(sleeper, 0) == 0 {
                // Said, and the status left at 0: a failed exit test gives its caller nothing to read.
                fputs("the sleeper was still there fifteen seconds after a limit of half a second\n", stderr)
                kill(sleeper, SIGKILL)
            }
            exit(0)
        }
        let said = String(decoding: result?.standardErrorContent ?? [], as: UTF8.self)
        #expect(said.isEmpty, "\(said)")
    }

    /// A program that has ended is reaped when its caller lets go, whatever the caller said or did not
    /// say first. The launcher reaps a program once it has ended and its output has been said to have
    /// ended, or it was stopped; a caller that read the answer and let go without a word left the ended
    /// program in the process table for as long as this process ran. Letting go now counts as saying so.
    /// Each way a caller can let go: at once, after reading, and after reading and waiting for the end.
    @Test func aProgramThatIsLetGoIsReaped() async throws {
        func atOnce() throws -> pid_t {
            try Launcher.Detached(spawning: "/usr/bin/true", []).pid
        }
        func afterReading() throws -> pid_t {
            let child = try Launcher.Detached(spawning: "/bin/echo", ["said"], captureErrors: true)
            _ = child.output.readDataToEndOfFile()
            _ = child.errorOutput?.readDataToEndOfFile()
            return child.pid
        }
        func afterWaiting() throws -> pid_t {
            let child = try Launcher.Detached(spawning: "/bin/echo", ["said"])
            _ = child.output.readDataToEndOfFile()
            #expect(child.waitForExit(timeout: .now() + 10))
            return child.pid
        }
        for (how, pid) in [("at once", try atOnce()), ("after reading", try afterReading()), ("after reading and waiting", try afterWaiting())] {
            // kill with no signal finds an ended program for as long as nobody has reaped it
            var there = true
            for _ in 0..<300 where there {
                try await Task.sleep(nanoseconds: 50_000_000)
                there = kill(pid, 0) == 0
            }
            #expect(!there, "the program let go \(how) was still in the process table fifteen seconds later")
        }
    }

    private func standIn(_ body: String) throws -> String {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ssh-\(UUID().uuidString)")
        try writeScript(file, body)
        return file.path
    }

    /// A host that takes the connection and never answers: the pane goes on with the reason, and ssh is ended.
    @Test func aSilentHostIsGivenUpOn() async {
        // A busy test executor can delay resuming the caller long after the child has ended.
        await #expect(processExitsWith: .success) { try await RemoteProbeTests().aSilentHostIsGivenUpOnApart() }
    }

    func aSilentHostIsGivenUpOnApart() async throws {
        let pid = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ssh-pid-\(UUID().uuidString)").path
        let ssh = try standIn("echo $$ > '\(pid)'; exec sleep 60")
        defer { for path in [ssh, pid] { try? FileManager.default.removeItem(atPath: path) } }
        let began = DispatchTime.now()
        let answer = await Launcher.probeRemoteShell(host: "box", ssh: ssh, timeout: 1)
        #expect(DispatchTime.now() < began + 10)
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
