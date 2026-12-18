#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import XHSCore

/// D38: `make smoke` failed in an agy pane, and only there: "in a login shell contained false". agy's shell tool
/// runs commands on a terminal of its own, so Dojo started there has a controlling terminal, as it has in
/// Terminal.app and has not in a Claude pane's tool or on CI. `helpLists` started its login shell with
/// Foundation's Process, which puts the child in a process group of its own: a background group of that
/// terminal, where an interactive shell is stopped (SIGTTIN) until the time runs out. The shell it asks now runs
/// in a session of its own, with no controlling terminal, as a pane's harness does in the pane's own terminal.
@Suite struct HelpListsTests {
    /// A test that expects a yes gives the question the suite's bound and not the five seconds a pane
    /// gets: a login shell can take longer than that to start on a machine where much runs at once,
    /// and the limit keeps its time now, so the answer at five seconds is the no it was made to be.
    /// The limit itself has its own tests.
    @Test func theShellItAsksRunsInASessionOfItsOwnWithNoTerminal() async {
        // ps writes s in the state of a session leader, and ?? for no controlling terminal (? on Linux)
        #expect(await Launcher.helpLists("session-leader", command: #"case $(ps -o stat= -p $$) in *s*) echo session-leader;; esac"#,
                                         loginShell: "/bin/sh", timeout: wellBeforeTheProgramWouldEnd))
        #expect(await Launcher.helpLists("no-terminal", command: #"case $(ps -o tty= -p $$) in *"?"*) echo no-terminal;; esac"#,
                                         loginShell: "/bin/sh", timeout: wellBeforeTheProgramWouldEnd))
    }

    /// As before: what the shell prints is what is asked about, and no answer in time is a no.
    @Test func itAnswersAsBefore() async {
        await #expect(processExitsWith: .success) { await HelpListsTests().answersApart() }
    }

    func answersApart() async {
        #expect(await Launcher.helpLists("--session-id", command: "printf '%s\\n' --session-id", loginShell: "/bin/sh",
                                         timeout: wellBeforeTheProgramWouldEnd))
        #expect(!(await Launcher.helpLists("--session-id", command: "echo nothing of the kind", loginShell: "/bin/sh")))
        let start = DispatchTime.now()
        #expect(!(await Launcher.helpLists("late", command: "sleep 30; echo late", loginShell: "/bin/sh", timeout: 1)))
        #expect(DispatchTime.now() < start + wellBeforeTheProgramWouldEnd, "the time limit still holds")
    }

    /// The shell gets this process's environment, as it did. In a process of its own, where the variable
    /// is set: set here, it would be set for every test running beside this one.
    @Test func theShellGetsThisProcessesEnvironment() async {
        await #expect(processExitsWith: .success) {
            setenv("DOJO_HELPLISTS_TEST", "carried", 1)
            let carried = await Launcher.helpLists("carried", command: #"echo "$DOJO_HELPLISTS_TEST""#, loginShell: "/bin/sh",
                                                   timeout: wellBeforeTheProgramWouldEnd)
            exit(carried ? 0 : 1)
        }
    }

    #if canImport(Darwin)
    /// The real reason, where it happened: Dojo with a controlling terminal of its own, as when it is started
    /// from a terminal, and the owner's login shell, zsh, interactive. Under Foundation's Process the shell was
    /// in a background group of that terminal, stopped until the time ran out, and the answer was no. The
    /// check runs in a child process of its own, which takes a new terminal, so the tests' own run is not
    /// touched; zsh reads no profile of the owner's (ZDOTDIR, in that process only), and stops without one.
    @Test func anInteractiveZshAnswersWhereDojoHasATerminal() async {
        await #expect(processExitsWith: .success) {
            guard setsid() != -1 else { exit(2) }
            let master = posix_openpt(O_RDWR | O_NOCTTY)
            guard master >= 0, grantpt(master) == 0, unlockpt(master) == 0, let name = ptsname(master) else { exit(3) }
            let terminal = open(name, O_RDWR)
            // TIOCSCTTY, _IO('t', 97), which Swift does not import: the terminal becomes this session's
            guard terminal >= 0, ioctl(terminal, UInt(0x2000_7461)) == 0, tcgetpgrp(terminal) == getpgrp() else { exit(4) }
            let folder = fixtureDirectory.appendingPathComponent("zdotdir-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            setenv("ZDOTDIR", folder.path, 1)
            let answer = await Launcher.helpLists("--session-id", command: "printf '%s\\n' --session-id", loginShell: "/bin/zsh",
                                                  timeout: 10)
            try? FileManager.default.removeItem(at: folder)
            exit(answer ? 0 : 1)
        }
    }
    #endif

    /// At the time limit the shell ends, and so does what it started (the second read of #114): SIGTERM to the
    /// shell alone ended neither a shell that ignores it, as an interactive one does, nor a program the shell
    /// left behind holding its output, which kept the pipe, the thread reading it and the shell's exit for as
    /// long as it ran. Each shell writes its own pid and the program's; both must be gone, the shell reaped.
    @Test func atTheTimeLimitTheShellAndWhatItStartedAreGone() async {
        await #expect(processExitsWith: .success) { try await HelpListsTests().shellDeadlineApart() }
    }

    func shellDeadlineApart() async throws {
        let folder = fixtureDirectory.appendingPathComponent("helplists-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        // The real login shell is exercised above. Here both processes must
        // exist before the one second limit. Reading login profiles can
        // consume that second before the command writes either number.
        let shell = folder.appendingPathComponent("shell")
        try TestProgram.writeScript("#!/bin/sh\nexec /bin/sh -i -c \"$4\"\n", to: shell)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)
        let ways = ["ignores": #"trap "" TERM; echo $$ >> PIDS; sleep 30 & echo $! >> PIDS; wait"#,
                    "left": #"echo $$ >> PIDS; sleep 30 & echo $! >> PIDS"#]
        for (way, script) in ways {
            let pids = folder.appendingPathComponent(way).path
            let start = DispatchTime.now()
            #expect(!(await Launcher.helpLists("never", command: script.replacingOccurrences(of: "PIDS", with: Shell.quote(pids)),
                                               loginShell: shell.path, timeout: 1)), "\(way)")
            #expect(DispatchTime.now() < start + wellBeforeTheProgramWouldEnd, "\(way)")
            let written = (try? String(contentsOfFile: pids, encoding: .utf8)) ?? ""
            let started = written.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
            #expect(started.count == 2, "\(way): \(written.debugDescription)")
            // gone: no process has the pid, not even a zombie, which still answers kill(pid, 0)
            func gone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
            let until = DispatchTime.now() + 5
            while DispatchTime.now() < until, !started.allSatisfy(gone) { try await Task.sleep(nanoseconds: 50_000_000) }
            #expect(started.allSatisfy(gone), "\(way): \(started.map { "\($0) \(gone($0) ? "gone" : "still there")" })")
            for pid in started where !gone(pid) { kill(pid, SIGKILL) }
        }
    }

    /// When the program has ended, its pid stays its own until Detached reaps it (the second read of #114):
    /// the wait outside the lock reaped it before the lock said so, and a stop() in between signalled a pid
    /// that could be another program's by then. Here the moment is the one stop() could take: right after
    /// the wait saw the end, the pid is still the program's, a zombie. And it is reaped in the end.
    @Test func whenTheProgramEndsItsPidIsItsOwnUntilItIsReaped() async throws {
        let seen = Seen()
        let child = try #require(Launcher.Detached("/bin/sh", ["-c", "exit 3"], onExit: { pid in seen.note(kill(pid, 0) == 0) }))
        _ = child.output.readDataToEndOfFile()
        child.outputEnded()
        let until = Date().addingTimeInterval(5)
        while Date() < until, seen.stillItsOwn == nil || !(kill(child.pid, 0) == -1 && errno == ESRCH) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(seen.stillItsOwn == true, "the pid was the program's when the wait saw it end")
        #expect(kill(child.pid, 0) == -1 && errno == ESRCH, "and it is reaped")
        child.stop()
    }

    /// D75 (F15): a process spawned by another thread between `pipe()` and closing the write end in
    /// `Detached.init` must not inherit the pipe's write end, or `readDataToEndOfFile()` and `exitCode()`
    /// wait for that bystander instead of the program. Both stdout and stderr pipes must be close-on-exec.
    @Test func aProcessStartedDuringDetachedInitDoesNotKeepItsPipe() async throws {
        func spawnBystander() -> pid_t {
            var pid: pid_t = 0
            let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil]
            defer { for a in arguments { free(a) } }
            return posix_spawn(&pid, "/bin/sleep", nil, nil, arguments, nil) == 0 ? pid : -1
        }

        func readWithLimit(_ read: @escaping @Sendable () -> (text: String, code: Int32)) async -> (text: String, code: Int32)? {
            await withCheckedContinuation { continuation in
                final class Gate: @unchecked Sendable {
                    private let lock = NSLock()
                    private var continuation: CheckedContinuation<(text: String, code: Int32)?, Never>?
                    init(_ continuation: CheckedContinuation<(text: String, code: Int32)?, Never>) { self.continuation = continuation }
                    func finish(_ value: (text: String, code: Int32)?) {
                        lock.lock()
                        let c = continuation
                        continuation = nil
                        lock.unlock()
                        c?.resume(returning: value)
                    }
                }
                let gate = Gate(continuation)
                // Threads of this test's own, not blocks on the shared queue. With that queue's threads
                // all taken, neither block ran until one was free; then both were due at once, and "no
                // answer" could win over an answer that takes microseconds. On a hosted Mac in a stall
                // of twenty seconds this test failed that way, for a reason that was not its subject.
                let answered = DispatchSemaphore(value: 0)
                Thread.detachNewThread {
                    gate.finish(read())
                    answered.signal()
                }
                Thread.detachNewThread {
                    if answered.wait(timeout: .now() + 2) == .timedOut { gate.finish(nil) }
                }
            }
        }

        var bystander: pid_t = -1
        let child = try #require(Launcher.Detached("/bin/sh", ["-c", "echo hi"], beforeSpawn: {
            bystander = spawnBystander()
        }))
        try #require(bystander > 0)
        defer {
            child.stop()
            kill(bystander, SIGKILL)
            var status: Int32 = 0
            waitpid(bystander, &status, 0)
        }
        #expect(fcntl(child.output.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0, "Detached output fd must be close-on-exec")

        let got = await readWithLimit {
            let data = child.output.readDataToEndOfFile()
            child.outputEnded()
            return (String(decoding: data, as: UTF8.self), child.exitCode())
        }
        #expect(got != nil, "the bystander inherited the pipe write end and kept output open")
        #expect(got?.text == "hi\n")
        #expect(got?.code == 0)

        // Same check for the optional stderr pipe used by Relay.
        var errBystander: pid_t = -1
        let withErr = try Launcher.Detached(spawning: "/bin/sh", ["-c", "echo err >&2"], captureErrors: true, beforeSpawn: {
            errBystander = spawnBystander()
        })
        try #require(errBystander > 0)
        defer {
            withErr.stop()
            kill(errBystander, SIGKILL)
            var status: Int32 = 0
            waitpid(errBystander, &status, 0)
        }
        let errHandle = try #require(withErr.errorOutput)
        #expect(fcntl(withErr.output.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(errHandle.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)

        let errGot = await readWithLimit {
            let data = errHandle.readDataToEndOfFile()
            _ = withErr.output.readDataToEndOfFile()
            withErr.outputEnded()
            return (String(decoding: data, as: UTF8.self), withErr.exitCode())
        }
        #expect(errGot != nil, "the bystander inherited the stderr pipe write end and kept it open")
        #expect(errGot?.text == "err\n")
        #expect(errGot?.code == 0)
    }

    #if canImport(Darwin)
    /// The re-read of #114: the process table is read in two calls, its size and then its rows, and more
    /// processes than the room left over between the two gave ENOMEM, and no list: the jobs in the session
    /// were not ended. The read is tried again, with the room the table needs by then.
    @Test func aProcessTableThatGrewBetweenItsSizeAndItsReadIsReadAgain() {
        let stride = MemoryLayout<kinfo_proc>.stride
        var calls = 0
        let pids = Launcher.Detached.processes { buffer, size in
            calls += 1
            guard let buffer else { size = (calls < 3 ? 2 : 40) * stride; return 0 }   // the size asked: it grew
            guard size >= 40 * stride else { errno = ENOMEM; return -1 }              // too small for 40 now
            let rows = buffer.bindMemory(to: kinfo_proc.self, capacity: 40)
            for i in 0..<40 { rows[i] = kinfo_proc(); rows[i].kp_proc.p_pid = pid_t(1000 + i) }
            size = 40 * stride
            return 0
        }
        #expect(pids == (0..<40).map { pid_t(1000 + $0) })
        // and the real table, read the same way, has this process in it
        #expect(Launcher.Detached.processes().contains(getpid()))
    }
    #else
    /// Linux reads /proc, in one pass: the real table has this process in it.
    @Test func theProcessTableHasThisProcessInIt() {
        #expect(Launcher.Detached.processes().contains(getpid()))
    }
    #endif

    final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        var stillItsOwn: Bool? { lock.lock(); defer { lock.unlock() }; return value }
        func note(_ stillItsOwn: Bool) { lock.lock(); value = stillItsOwn; lock.unlock() }
    }
}
