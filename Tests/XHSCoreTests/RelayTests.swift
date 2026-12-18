#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import XHSCore

/// A folder with a config and a program, removed with the test.
private final class Rig {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-\(UUID().uuidString)")
    var config: URL { dir.appendingPathComponent("relay") }
    var program: URL { dir.appendingPathComponent("tool") }

    init(script: String = "#!/bin/sh\nprintf '%s|' \"$RELAY_PANE\" \"$@\"\n") throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Written by a child process (`writeProgram`), so that this process never has the program open for
        // writing. Linux runs no file that is open for writing ("Text file busy"), and a process that a
        // test beside this one starts carries every open file of this process until it has become its
        // own program. A descriptor that closes on exec made that an instant and not the process's life;
        // the tests that start the program without asking again still met the instant now and then.
        try writeProgram(program, script)
        try (program.path + "\n").write(to: config, atomically: true, encoding: .utf8)
        chmod(config.path, 0o644)
    }

    deinit { try? FileManager.default.removeItem(at: dir) }
}

@Suite struct RelayConfigTests {
    @Test func noConfigIsOff() {
        let missing = URL(fileURLWithPath: "/no/such/relay")
        #expect(Relay.program(config: missing) == nil)
    }

    @Test func aGoodConfigNamesTheProgram() throws {
        let rig = try Rig()
        #expect(Relay.program(config: rig.config) == .success(rig.program.path))
    }

    @Test func aPackagedProgramIsAllowedButTheConfigMustStillBeMine() throws {
        let rig = try Rig()
        let packaged = "/usr/bin/true"
        var info = stat()
        try #require(stat(packaged, &info) == 0 && info.st_uid == 0)
        try packaged.write(to: rig.config, atomically: true, encoding: .utf8)
        chmod(rig.config.path, 0o644)
        #expect(Relay.program(config: rig.config) == .success(packaged))
        if getuid() != 0 {
            #expect(Relay.program(config: URL(fileURLWithPath: packaged)) == .failure("the relay config belongs to another user"))
        }
    }

    @Test func aUserProgramInAPrivateGroupFolderStillWorks() throws {
        let rig = try Rig()
        chmod(rig.dir.path, 0o775)
        if !Relay.ownsGroup(getgid()) {
            guard case .failure(let why)? = Relay.program(config: rig.config) else {
                Issue.record("accepted a shared folder")
                return
            }
            #expect(why.contains("folder"))
            return
        }
        #expect(Relay.program(config: rig.config) == .success(rig.program.path))
    }

    @Test func sharedAndForeignFoldersAreRefusedByName() {
        var info = stat()
        info.st_uid = getuid()
        info.st_gid = getgid()
        info.st_mode = S_IFDIR | 0o775
        #expect(Relay.unsafeFolder(info, path: "/dir", privateGroup: { $0 == getgid() }) == nil)
        #expect(Relay.unsafeFolder(info, path: "/dir", privateGroup: { _ in false })?.contains("/dir") == true)
        info.st_mode = S_IFDIR | 0o777
        #expect(Relay.unsafeFolder(info, path: "/dir", privateGroup: { _ in true })?.contains("/dir") == true)
        info.st_mode = S_IFDIR | 0o755
        info.st_uid = getuid() == 501 ? 502 : 501
        #expect(Relay.unsafeFolder(info, path: "/dir", privateGroup: { _ in true })?.contains("/dir") == true)
    }

    @Test func theProgramAndConfigCannotBeReplacedThroughAnAncestor() throws {
        for what in ["config", "program"] {
            let rig = try Rig()
            let shared = rig.dir.appendingPathComponent("shared")
            let inside = shared.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            let file = what == "config" ? rig.config : rig.program
            let moved = inside.appendingPathComponent("file")
            try FileManager.default.moveItem(at: file, to: moved)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: moved)
            chmod(shared.path, 0o777)
            guard case .failure(let why)? = Relay.program(config: rig.config) else {
                Issue.record("accepted a replaceable \(what)")
                continue
            }
            #expect(why.contains("/shared"))
        }
    }

    @Test func aLinkInAReplaceableFolderCannotAuthorizeARootProgram() throws {
        guard getuid() != 0 else { return }
        let rig = try Rig()
        let link = rig.dir.appendingPathComponent("packaged")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/usr/bin/true")
        try link.path.write(to: rig.config, atomically: true, encoding: .utf8)
        chmod(rig.config.path, 0o644)
        guard case .failure(let why)? = Relay.program(config: rig.config) else { Issue.record("accepted"); return }
        #expect(why.contains("folder") && why.contains("/"))
    }

    @Test func packageFilesAndFoldersMustBeProtected() {
        for folder in [true, false] {
            var info = stat()
            info.st_mode = (folder ? S_IFDIR : S_IFREG) | 0o755
            #expect(Relay.unsafePackagePart(info, path: "/pkg", folder: folder) == nil)
            for bit in [mode_t(0o020), mode_t(0o002)] {
                info.st_mode |= bit
                #expect(Relay.unsafePackagePart(info, path: "/pkg", folder: folder)?.contains("/pkg is writable") == true)
                info.st_mode &= ~bit
            }
            info.st_uid = getuid() == 501 ? 502 : 501
            #expect(Relay.unsafePackagePart(info, path: "/pkg", folder: folder)?.contains("expected root") == true)
            if !folder { #expect(Relay.unsafe(info, "program") != nil) }
        }
    }

    @Test func aRelativePathIsRefused() throws {
        let rig = try Rig()
        try "tool\n".write(to: rig.config, atomically: true, encoding: .utf8)
        #expect(Relay.program(config: rig.config) == .failure("the relay program must be an absolute path"))
    }

    @Test func aProgramOthersCanWriteIsRefused() throws {
        let rig = try Rig()
        chmod(rig.program.path, 0o777)
        guard case .failure(let why)? = Relay.program(config: rig.config) else { Issue.record("not refused"); return }
        #expect(why.contains("writable"))
    }

    @Test func aConfigOthersCanWriteIsRefused() throws {
        let rig = try Rig()
        chmod(rig.config.path, 0o666)
        guard case .failure(let why)? = Relay.program(config: rig.config) else { Issue.record("not refused"); return }
        #expect(why.contains("writable"))
    }

    @Test func aProgramThatCannotRunIsRefused() throws {
        let rig = try Rig()
        chmod(rig.program.path, 0o644)
        guard case .failure(let why)? = Relay.program(config: rig.config) else { Issue.record("not refused"); return }
        #expect(why.contains("executable"))
    }

    @Test func aFolderIsNotAProgram() throws {
        let rig = try Rig()
        try (rig.dir.path + "\n").write(to: rig.config, atomically: true, encoding: .utf8)
        guard case .failure? = Relay.program(config: rig.config) else { Issue.record("not refused"); return }
    }
}

@Suite struct RelayWordsTests {
    @Test func wordsAreStrings() {
        #expect(Relay.words(["a", "b c"]) == .success(["a", "b c"]))
        #expect(Relay.words("a") == .failure("args must be a list of words"))
        #expect(Relay.words([1, 2]) == .failure("args must be a list of words"))
        #expect(Relay.words(nil) == .failure("args must be a list of words"))
    }

    @Test func thereMustBeAWordAndNotTooMany() {
        #expect(Relay.words([String]()) == .failure("nothing to relay"))
        guard case .failure = Relay.words(Array(repeating: "x", count: Relay.maxWords + 1)) else { Issue.record("not refused"); return }
        #expect(Relay.words(Array(repeating: "x", count: Relay.maxWords)) == .success(Array(repeating: "x", count: Relay.maxWords)))
    }

    @Test func aLongWordOrANulIsRefused() {
        guard case .failure = Relay.words([String(repeating: "x", count: Relay.maxWordBytes + 1)]) else { Issue.record("not refused"); return }
        guard case .failure = Relay.words(["a\0b"]) else { Issue.record("not refused"); return }
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func set(_ value: Int) { lock.lock(); n = value; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

@Suite struct RelayRunTests {
    private func run(_ rig: Rig, _ words: [String], pane: String = "p", timeout: TimeInterval = 5) async -> Relay.Outcome {
        // The rig's program was written a moment ago. On Linux a test beside this one that starts a
        // process then carries the open file into its child, until the child's exec closes it (the rig
        // opens it to close on exec), and the kernel refuses to run a file that is open for writing
        // ("Text file busy"). That is the test's own doing, never the relay's, whose program is a file
        // that was there before: so it asks again, for the instant that lasts.
        for _ in 0..<50 {
            let out = await once(rig, words, pane: pane, timeout: timeout)
            if out.code != 127 || !out.stderr.contains("Text file busy") { return out }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return await once(rig, words, pane: pane, timeout: timeout)
    }

    private func once(_ rig: Rig, _ words: [String], pane: String, timeout: TimeInterval) async -> Relay.Outcome {
        await withCheckedContinuation { c in
            Relay.run(program: rig.program.path, words: words, pane: pane, timeout: timeout) { c.resume(returning: $0) }
        }
    }

    @Test func wordsReachTheProgramAsTheyAre() async throws {
        let out = await run(try Rig(), ["a b", "$(touch /tmp/relay-never)", "; rm -rf x", "`id`", "--flag"], pane: "the-pane")
        #expect(out.code == 0, "code \(out.code), stderr \(out.stderr)")
        #expect(out.stdout == "the-pane|a b|$(touch /tmp/relay-never)|; rm -rf x|`id`|--flag|")
        #expect(!FileManager.default.fileExists(atPath: "/tmp/relay-never"))
    }

    @Test func theExitCodeAndStderrComeBack() async throws {
        let out = await run(try Rig(script: "#!/bin/sh\necho nope >&2\nexit 3\n"), ["x"])
        #expect(out.code == 3 && out.stderr == "nope\n" && !out.timedOut, "code \(out.code), stderr \(out.stderr)")
    }

    /// The program gets the three variables the relay gives it and nothing of this process's own. What
    /// it has is read back whole, so nothing is set in this process to look for: a test that changes
    /// the process's environment changes it for every test running beside it.
    @Test func theEnvironmentIsMinimal() async throws {
        let out = await run(try Rig(script: "#!/bin/sh\n/usr/bin/env\n"), ["x"], pane: "p")
        let names = Set(out.stdout.split(separator: "\n").compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        // the relay's three, and what a shell notes for itself as it starts
        let given: Set = ["PATH", "HOME", "RELAY_PANE"], shells: Set = ["PWD", "OLDPWD", "SHLVL", "_"]
        #expect(names.isSuperset(of: given), "code \(out.code), stderr \(out.stderr), has \(names.sorted())")
        #expect(names.subtracting(given).subtracting(shells).isEmpty, "more than the relay gives: \(names.subtracting(given).subtracting(shells).sorted())")
        // and this process does have more than that to leak, or the line above would say nothing
        let own = Set(ProcessInfo.processInfo.environment.keys)
        #expect(!own.subtracting(given).subtracting(shells).isEmpty, "this process has nothing else in its environment")
    }

    /// D72: the output of a program that ran and ended is its answer, however busy the app is. The reading
    /// was left to two more blocks on the shared queue, and the run waited half a second for them: with the
    /// queue's threads all taken (here by the other runs, each waiting for its program), the blocks had not
    /// begun, and a program that printed and exited with 0 came back with nothing.
    @Test func manyRunsAtOnceEachGetTheirOutput() async throws {
        let rig = try Rig(script: "#!/bin/sh\necho \"out $1\"\necho \"err $1\" >&2\n")
        let count = 400
        let outcomes = await withTaskGroup(of: (Int, Relay.Outcome).self) { group in
            for i in 0..<count { group.addTask { (i, await self.run(rig, ["\(i)"], timeout: 60)) } }
            var all: [(Int, Relay.Outcome)] = []
            for await one in group { all.append(one) }
            return all
        }
        let lost = outcomes.filter { $0.1.stdout != "out \($0.0)\n" || $0.1.stderr != "err \($0.0)\n" || $0.1.code != 0 }
        #expect(lost.isEmpty, "\(lost.count) of \(count) lost output; first: \(String(describing: lost.first))")
    }

    /// The second read of #143: a program that closes its output and goes on working leaves two pipes at
    /// their end, which poll reports at once, every time. The run must wait for the program, not spin.
    @Test func aProgramThatClosedItsOutputIsWaitedForNotSpunOn() async throws {
        let rig = try Rig(script: "#!/bin/sh\necho early\nexec >&- 2>&-\nsleep 1\nexit 4\n")
        let (out, looks): (Relay.Outcome, Int) = await withCheckedContinuation { c in
            let count = Counter()
            Relay.run(program: rig.program.path, words: ["x"], pane: "p", timeout: 10, looked: { count.set($0) }) {
                c.resume(returning: ($0, count.value))
            }
        }
        #expect(out.code == 4 && out.stdout == "early\n" && !out.timedOut, "code \(out.code), stderr \(out.stderr)")
        #expect(looks < 200, "looked \(looks) times in a second")
    }

    /// A program past its time whose own child lives on: the answer comes when the program is killed, not
    /// when its child ends. On Linux Foundation reports a process's end only once the children it left
    /// have ended too, and the run waited for that word without limit: here until the sleep was over, and
    /// for a child that never ends, for good. The bound is wide for a busy machine: with the fix it is two
    /// and a half seconds, without it the sleep's forty.
    @Test func aProgramPastItsTimeIsAnsweredThoughItsChildLivesOn() async throws {
        for script in ["#!/bin/sh\nsleep 40\n", "#!/bin/sh\nexec >&- 2>&-\nsleep 40\n"] {
            let began = Date()
            let out = await run(try Rig(script: script), ["x"], timeout: 0.5)
            #expect(out.timedOut, "\(script)")
            #expect(Date().timeIntervalSince(began) < 25, "\(script)")
        }
    }

    /// Once the answer has gone back, the run's ends of the pipes are closed, also while a child the program
    /// left behind on a normal exit lives on. The child sees it: it writes a line every fifth of a second,
    /// and the first write after the close fails.
    @Test func theRunsEndsOfThePipesAreClosedWithTheAnswer() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("relay-closed-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let child = "trap '' PIPE; i=0; while [ $i -lt 100 ]; do echo line 2>/dev/null || { : > \"$1\"; exit 0; }; sleep 0.2; i=$((i+1)); done"
        let out = await run(try Rig(script: "#!/bin/sh\n(\(child)) &\n"), [marker.path], timeout: 5)
        #expect(out.code == 0 && !out.timedOut)
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(FileManager.default.fileExists(atPath: marker.path), "the child's write after the answer found the pipe closed")
    }

    /// The app starts panes at any moment, and a process started while a relayed program runs must not
    /// carry the relay's pipes with it. It did: the pipes were not marked to close on exec, so a process
    /// started in that time kept their reading ends for its whole life, and a child the program left
    /// behind could write on for as long as that process lived (seen as the test above failing on a Mac
    /// in the whole suite, where the app's tests start panes). Here the other process is started on
    /// purpose, the plain way, while the program runs, and the program then exits normally leaving a child
    /// writing to the pipe.
    @Test func aProcessStartedMeanwhileDoesNotKeepTheRelaysPipes() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("relay-kept-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        let child = "trap '' PIPE; i=0; while [ $i -lt 100 ]; do echo line 2>/dev/null || { : > \"$1\"; exit 0; }; sleep 0.2; i=$((i+1)); done"
        let rig = try Rig(script: "#!/bin/sh\n(\(child)) &\nsleep 1\n")
        async let outcome = run(rig, [marker.path], timeout: 5)
        try await Task.sleep(nanoseconds: 400_000_000)
        // posix_spawn with no attributes: the child inherits every descriptor that is not close-on-exec.
        var bystander = pid_t()
        let arguments: [UnsafeMutablePointer<CChar>?] = [strdup("sleep"), strdup("60"), nil]
        defer { for a in arguments { free(a) } }
        try #require(posix_spawn(&bystander, "/bin/sleep", nil, nil, arguments, nil) == 0)
        defer { kill(bystander, SIGKILL); var status: Int32 = 0; waitpid(bystander, &status, 0) }
        let out = await outcome
        #expect(out.code == 0 && !out.timedOut)
        for _ in 0..<250 where !FileManager.default.fileExists(atPath: marker.path) { try await Task.sleep(nanoseconds: 100_000_000) }
        #expect(FileManager.default.fileExists(atPath: marker.path), "the bystander kept a reading end of the relay's pipe")
    }

    @Test func stdinIsClosed() async throws {
        let out = await run(try Rig(script: "#!/bin/sh\ncat\necho done\n"), ["x"])
        #expect(out.stdout == "done\n", "code \(out.code), stderr \(out.stderr)")
    }

    /// The bound in this test and the next is on the relay, which answers from a thread of its own. The caller
    /// is resumed by the threads the tests share: on a hosted Mac with three cores, in the whole suite, that
    /// came 16 and 17 seconds after a limit of 0.3, and one test was reported ended 9 seconds after its last
    /// check. So both run in a process of their own, timed by a clock that only goes forward.
    @Test func aProgramThatHangsIsKilled() async {
        await #expect(processExitsWith: .success) { try await RelayRunTests().aProgramThatHangsIsKilledApart() }
    }

    func aProgramThatHangsIsKilledApart() async throws {
        let began = DispatchTime.now()
        let out = await run(try Rig(script: "#!/bin/sh\nexec sleep 30\n"), ["x"], timeout: 0.3)
        #expect(out.timedOut && out.code != 0)
        #expect(DispatchTime.now() < began + wellBeforeTheProgramWouldEnd)
    }

    @Test func aProgramThatIgnoresTerminationIsKilled() async {
        await #expect(processExitsWith: .success) { try await RelayRunTests().aProgramThatIgnoresTerminationIsKilledApart() }
    }

    func aProgramThatIgnoresTerminationIsKilledApart() async throws {
        let began = DispatchTime.now()
        let out = await run(try Rig(script: "#!/bin/sh\ntrap '' TERM\nwhile :; do sleep 1; done\n"), ["x"], timeout: 0.3)
        #expect(out.timedOut)
        #expect(DispatchTime.now() < began + wellBeforeTheProgramWouldEnd)
    }

    /// D74 (F14): a relayed program past its time limit must end its own children too, whether they take
    /// SIGTERM or ignore it, and whether the parent exits on SIGTERM or ignores it as well.
    @Test func aProgramPastItsTimeEndsItsChildren() async {
        // A busy test executor can delay resuming the caller long after the child has ended.
        await #expect(processExitsWith: .success) { try await RelayRunTests().aProgramPastItsTimeEndsItsChildrenApart() }
    }

    func aProgramPastItsTimeEndsItsChildrenApart() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("relay-children-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let ownGroup = """
            #!/bin/bash
            set -m
            echo $$ >> "$1"
            (trap '' TERM; exec sleep 40) &
            c=$!
            pgid=$(ps -o pgid= -p "$c" | tr -d ' ')
            if [ "$pgid" != "$c" ]; then
                echo "child pgid=$pgid expected $c" >&2
                kill -9 "$c" 2>/dev/null
                exit 2
            fi
            echo "$c" >> "$1"
            wait
            """
        let ways: [(String, TimeInterval, String)] = [
            ("plain", 0.5, "#!/bin/sh\necho $$ >> \"$1\"\nsleep 40 &\necho $! >> \"$1\"\nwait\n"),
            ("child-ignores-term", 0.5, "#!/bin/sh\necho $$ >> \"$1\"\n(trap '' TERM; exec sleep 40) &\necho $! >> \"$1\"\nwait\n"),
            ("both-ignore-term", 0.5, "#!/bin/sh\ntrap '' TERM\necho $$ >> \"$1\"\n(trap '' TERM; exec sleep 40) &\necho $! >> \"$1\"\nwait\n"),
            ("own-group", 1.0, ownGroup + "\n"),
        ]
        func gone(_ pid: pid_t) -> Bool { kill(pid, 0) == -1 && errno == ESRCH }
        for (way, shortest, script) in ways {
            // The limit is one the program has reached with its child started, and no shorter. Half a
            // second is that on most machines. On one where much runs at once the shell had not written
            // a line by then: the relay ended it at its limit, on time, and there was no child yet to ask
            // about. That is the limit doing its work and says nothing of children, so the way is tried
            // again with twice the time, up to eight seconds, until the program got that far.
            var limit = shortest
            var checked = false
            while !checked {
                let pids = folder.appendingPathComponent("\(way)-\(limit)").path
                let began = DispatchTime.now()
                let out = await run(try Rig(script: script), [pids], timeout: limit)
                #expect(out.timedOut, "\(way): code=\(out.code) stderr=\(out.stderr.debugDescription)")
                #expect(DispatchTime.now() < began + (limit + wellBeforeTheProgramWouldEnd), "\(way)")
                let written = (try? String(contentsOfFile: pids, encoding: .utf8)) ?? ""
                let started = written.split(separator: "\n").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
                defer { for pid in started where !gone(pid) { kill(pid, SIGKILL) } }
                if started.count < 2, limit < 8 {
                    // whatever it did start is ended like the rest, checked or not
                    let until = DispatchTime.now() + 3
                    while DispatchTime.now() < until, !started.allSatisfy(gone) { try await Task.sleep(nanoseconds: 50_000_000) }
                    limit *= 2
                    continue
                }
                checked = true
                #expect(started.count == 2, "\(way), with \(limit) s: \(written.debugDescription) stderr=\(out.stderr.debugDescription)")
                let until = DispatchTime.now() + 3
                while DispatchTime.now() < until, !started.allSatisfy(gone) { try await Task.sleep(nanoseconds: 50_000_000) }
                #expect(started.allSatisfy(gone), "\(way): \(started.map { "\($0) \(gone($0) ? "gone" : "still there")" })")
            }
        }
    }

    /// MUST KEEP: a program past its time gets SIGTERM first, so a cooperative program can clean up before
    /// SIGKILL ends the session a second later.
    @Test func aProgramPastItsTimeGetsTermBeforeKill() async throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("relay-term-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }
        // The program says when it is ready to be told, and the limit is one it has reached ready: a
        // shell that had not yet set its trap when the limit came says nothing about the order of the
        // two signals. Tried with twice the time, up to eight seconds, until it was ready.
        let script = "#!/bin/sh\ntrap 'echo caught > \"$1\"; exit 0' TERM\n: > \"$1.ready\"\nsleep 40 &\nwait\n"
        var limit = 0.5
        while true {
            try? FileManager.default.removeItem(atPath: marker.path + ".ready")
            let out = await run(try Rig(script: script), [marker.path], timeout: limit)
            #expect(out.timedOut)
            let ready = FileManager.default.fileExists(atPath: marker.path + ".ready")
            if !ready, limit < 8 {
                limit *= 2
                continue
            }
            try? FileManager.default.removeItem(atPath: marker.path + ".ready")
            let text = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
            #expect(text == "caught\n", "program did not get SIGTERM before SIGKILL, with \(limit) s: \(text.debugDescription)")
            break
        }
    }

    @Test func outputIsCapped() async throws {
        let out = await run(try Rig(script: "#!/bin/sh\nhead -c 300000 /dev/zero | tr '\\0' x\n"), ["x"])
        #expect(out.code == 0 && out.stdout.utf8.count == Relay.maxOutputBytes && out.truncated)
    }
}

@Suite @MainActor struct RelayBusTests {
    let bus = Bus()
    let token: String

    init() {
        bus.submitDelay = 0
        token = bus.add(name: "remote-1", kind: .claude, io: MockIO())
    }

    private func ask(_ args: Any, token: String?) async -> (handled: Bool, status: Int, json: [String: Any]) {
        let body = try! JSONSerialization.data(withJSONObject: ["args": args])
        return await withCheckedContinuation { c in
            var answered = false
            let handled = bus.relay(path: "/relay", token: token, body: body) { status, data in
                answered = true
                let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                c.resume(returning: (true, status, json))
            }
            if !handled && !answered { c.resume(returning: (false, 0, [:])) }
        }
    }

    @Test func withNoConfigTheRouteIsNotThere() async {
        bus.relayConfig = URL(fileURLWithPath: "/no/such/relay")
        #expect(await ask(["x"], token: token).handled == false)
        let unknown = bus.handle(path: "/frobnicate", token: token, body: Data())
        let relay = bus.handle(path: "/relay", token: token, body: Data())
        #expect(relay.status == unknown.status)
        let text = String(decoding: relay.body, as: UTF8.self).replacingOccurrences(of: "'relay'", with: "'frobnicate'")
        #expect(text == String(decoding: unknown.body, as: UTF8.self))
    }

    @Test func withNoConfigSetTheRouteIsNotThere() async {
        #expect(await ask(["x"], token: token).handled == false)
    }

    @Test func otherRoutesAreNotTakenByTheRelay() async throws {
        let rig = try Rig()
        bus.relayConfig = rig.config
        #expect(bus.relay(path: "/panes", token: token, body: Data()) { _, _ in } == false)
    }

    @Test func thePaneNameComesFromTheToken() async throws {
        let rig = try Rig()
        bus.relayConfig = rig.config
        let out = await ask(["claim", "--as", "someone-else"], token: token)
        #expect(out.status == 200 && out.json["code"] as? Int == 0)
        #expect(out.json["stdout"] as? String == "remote-1|claim|--as|someone-else|")
    }

    @Test func theRecordKeepsTheCallerTheWordCountAndTheCodeNotTheWords() async throws {
        let rig = try Rig()
        bus.relayConfig = rig.config
        let folder = rig.dir.appendingPathComponent("audit")
        bus.record = BusRecord(directory: folder)
        _ = await ask(["claim", "R1.2"], token: token)
        _ = await ask(["x"], token: "wrong")
        let text = BusRecord.files(in: folder).compactMap { try? String(contentsOf: $0, encoding: .utf8) }.joined()
        let relays = text.split(separator: "\n").map { json(Data($0.utf8)) }.filter { $0["op"] as? String == "relay" }
        #expect(relays.count == 2)
        #expect(relays[0]["from"] as? String == "remote-1")
        #expect(relays[0]["words"] as? Int == 2)
        #expect(relays[0]["code"] as? Int == 0)
        #expect(relays[0]["outcome"] as? String == "ok")
        #expect(relays[1]["outcome"] as? String == "refused")
        #expect(relays[1]["status"] as? Int == 401)
        #expect(!text.contains("R1.2"))
    }

    @Test func aBadTokenRunsNothing() async throws {
        let rig = try Rig(script: "#!/bin/sh\ntouch \"$0.ran\"\n")
        bus.relayConfig = rig.config
        #expect(await ask(["x"], token: "wrong").status == 401)
        #expect(await ask(["x"], token: nil).status == 401)
        #expect(!FileManager.default.fileExists(atPath: rig.program.path + ".ran"))
    }

    @Test func aRefusedProgramRunsNothingAndSaysWhy() async throws {
        let rig = try Rig()
        chmod(rig.program.path, 0o777)
        bus.relayConfig = rig.config
        let out = await ask(["x"], token: token)
        #expect(out.status == 403 && (out.json["error"] as? String ?? "").contains("writable"))
    }

    @Test func badWordsRunNothing() async throws {
        let rig = try Rig()
        bus.relayConfig = rig.config
        #expect(await ask([1], token: token).status == 400)
    }

    @Test func oneRelayRunsAtATime() async throws {
        let gate = RelayGate()
        defer { gate.remove() }
        let rig = try Rig(script: gate.script)
        bus.relayConfig = rig.config
        let first = Task { @MainActor in await ask(["x"], token: token).status }
        // the first relay is running and stays so until the gate opens: no clock decides which comes first
        #expect(await gate.running())
        let second = await ask(["y"], token: token)
        #expect(second.status == 429)
        #expect(!gate.gaveUp)
        gate.open()
        #expect(await first.value == 200)
    }

    @Test func nothingIsTypedIntoAnyPane() async throws {
        let rig = try Rig()
        let io = MockIO()
        _ = bus.add(name: "other", kind: .claude, io: io)
        bus.relayConfig = rig.config
        _ = await ask(["x"], token: token)
        #expect(io.written.isEmpty)
    }
}

@MainActor private final class Flag {
    var isSet = false
}

/// The whole path, over loopback HTTP, as the app wires it.
@Suite @MainActor struct RelayOverHTTPTests {
    private func servedApart(_ bus: Bus) async throws -> BusServer {
        let server = try BusServer(port: 0) { path, token, body in bus.handle(path: path, token: token, body: body) }
        server.deferred = { path, token, body, reply in bus.relay(path: path, token: token, body: body, reply: reply) }
        let started: Error? = await withCheckedContinuation { c in server.start { c.resume(returning: $0) } }
        #expect(started == nil)
        return server
    }

    private func post(_ server: BusServer, _ op: String, _ args: [String: Any], token: String) async throws -> (Int, String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(server.port!)/\(op)")!)
        request.httpMethod = "POST"
        request.httpBody = body(args)
        request.setValue(token, forHTTPHeaderField: "X-Dojo-Token")
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    @Test func withNoConfigRelayAnswersAsAnyUnknownOperationDoes() async {
        await #expect(processExitsWith: .success) { try await RelayOverHTTPTests().withNoConfigRelayAnswersAsAnyUnknownOperationDoesApart() }
    }

    /// Run in a process of its own, by the test above.
    func withNoConfigRelayAnswersAsAnyUnknownOperationDoesApart() async throws {
        let bus = Bus()
        let token = bus.add(name: "a", kind: .claude, io: MockIO())
        bus.relayConfig = URL(fileURLWithPath: "/no/such/relay")
        let server = try await servedApart(bus)
        defer { server.stop() }
        let relay = try await post(server, "relay", ["args": ["x"]], token: token)
        let unknown = try await post(server, "frobnicate", ["args": ["x"]], token: token)
        #expect(relay.0 == 404 && relay.0 == unknown.0)
        #expect(relay.1.replacingOccurrences(of: "relay", with: "frobnicate") == unknown.1)
    }

    @Test func aConfiguredRelayRunsAndTheBusStaysFreeMeanwhile() async {
        await #expect(processExitsWith: .success) { try await RelayOverHTTPTests().aConfiguredRelayRunsAndTheBusStaysFreeMeanwhileApart() }
    }

    /// Run in a process of its own, by the test above.
    func aConfiguredRelayRunsAndTheBusStaysFreeMeanwhileApart() async throws {
        let gate = RelayGate()
        defer { gate.remove() }
        let rig = try Rig(script: gate.script)
        let bus = Bus()
        let token = bus.add(name: "a", kind: .claude, io: MockIO())
        bus.relayConfig = rig.config
        let server = try await servedApart(bus)
        defer { server.stop() }
        let relayAnswered = Flag()
        let slow = Task { @MainActor in
            let result = try await post(server, "relay", ["args": ["hello"]], token: token)
            relayAnswered.isSet = true
            return result
        }
        // The relay's program is running and cannot end before the gate opens. The bus answers another
        // request all the same, and the relay has not answered by then: the bus did not wait for it. This
        // was a clock before (an answer inside 0.3 seconds), which a slow runner missed at 0.33 (D36).
        #expect(await gate.running())
        #expect(try await post(server, "panes", [:], token: token).0 == 200)
        #expect(!gate.gaveUp && !relayAnswered.isSet, "the bus waited for the relay")
        gate.open()
        let result = try await slow.value
        #expect(result.0 == 200 && result.1.contains("a hello"))
    }
}
