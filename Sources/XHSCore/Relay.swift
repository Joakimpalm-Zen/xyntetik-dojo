#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// A check that passes with a value or fails with the reason, in words for the caller.
public enum Checked<Value: Equatable>: Equatable {
    case success(Value)
    case failure(String)
}

/// One program the owner configured, which any pane may ask this Mac to run: `dojo relay <words...>`.
///
/// Off unless `~/.dojo/relay` exists; with no file the bus has no such route. A pane chooses the words
/// and never the program. The words go to it as an argument vector, with no shell, so they are only ever
/// data to that program, which decides what it allows. The bus sets RELAY_PANE from the caller's token,
/// so a pane cannot speak under another's name. Nothing is typed into a terminal: the result goes back to
/// the caller, and like any relayed message it is never the owner's approval of anything.
public enum Relay {
    public static let maxWords = 32
    public static let maxWordBytes = 8192
    public static let maxOutputBytes = 65536
    public static let timeout: TimeInterval = 20

    public struct Outcome: Sendable {
        public var code: Int32
        public var stdout: String
        public var stderr: String
        public var timedOut: Bool
        public var truncated: Bool
    }

    /// The configured program, nil when there is no config. The config and the program are read on every
    /// call, and neither may be something another user could change.
    public static func program(config: URL) -> Checked<String>? {
        var info = stat()
        guard stat(config.path, &info) == 0 else { return nil }
        if let why = unsafe(info, "the relay config") { return .failure(why) }
        guard let text = try? String(contentsOf: config, encoding: .utf8) else {
            return .failure("the relay config cannot be read")
        }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/") else { return .failure("the relay program must be an absolute path") }
        guard stat(path, &info) == 0 else { return .failure("no relay program at \(path)") }
        if let why = unsafe(info, "the relay program") { return .failure(why) }
        guard info.st_mode & 0o111 != 0 else { return .failure("the relay program is not executable") }
        return .success(path)
    }

    static func unsafe(_ info: stat, _ what: String) -> String? {
        if info.st_mode & S_IFMT != S_IFREG { return "\(what) is not a regular file" }
        if info.st_uid != getuid() { return "\(what) belongs to another user" }
        if info.st_mode & 0o022 != 0 { return "\(what) is writable by others" }
        return nil
    }

    /// The words of a request, or why they are refused.
    public static func words(_ value: Any?) -> Checked<[String]> {
        guard let words = value as? [String] else { return .failure("args must be a list of words") }
        if words.isEmpty { return .failure("nothing to relay") }
        if words.count > maxWords { return .failure("more than \(maxWords) words") }
        for word in words {
            if word.utf8.count > maxWordBytes { return .failure("a word is longer than \(maxWordBytes) bytes") }
            if word.utf8.contains(0) { return .failure("a word holds a NUL") }
        }
        return .success(words)
    }

    /// Runs off the caller's thread and calls `finish` once, on no particular thread.
    ///
    /// The program's two pipes are read here, in this one block, until the program has ended and what it
    /// wrote has been taken. Not by further blocks on the shared queue: with that queue's threads all busy
    /// they had not begun when the program ended, and its output was lost with an exit code of 0 (D72).
    public static func run(program: String, words: [String], pane: String, timeout: TimeInterval = Relay.timeout,
                           finish: @escaping @Sendable (Outcome) -> Void) {
        run(program: program, words: words, pane: pane, timeout: timeout, looked: nil, finish: finish)
    }

    /// The same, telling a test how many times the run looked at the pipes and the program (`looked`).
    static func run(program: String, words: [String], pane: String, timeout: TimeInterval,
                    looked: (@Sendable (Int) -> Void)?, finish: @escaping @Sendable (Outcome) -> Void) {
        DispatchQueue.global().async {
            guard let outPipe = closingPipe(), let errPipe = closingPipe() else {
                finish(Outcome(code: 127, stdout: "", stderr: "no pipe for the relay program: \(String(cString: strerror(errno)))\n", timedOut: false, truncated: false))
                return
            }
            let process = Process(), exited = DispatchSemaphore(value: 0)
            process.executableURL = URL(fileURLWithPath: program)
            process.arguments = words
            process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "RELAY_PANE": pane]
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = outPipe.write
            process.standardError = errPipe.write
            process.terminationHandler = { _ in exited.signal() }
            do {
                try process.run()
            } catch {
                finish(Outcome(code: 127, stdout: "", stderr: "\(error)\n", timedOut: false, truncated: false))
                return
            }
            // The program has its own copies of the writing ends; with this side's closed, a pipe is at its
            // end when the program and its children have closed theirs.
            try? outPipe.write.close()
            try? errPipe.write.close()
            // The reading ends live as long as this block reads their descriptors.
            defer { withExtendedLifetime((outPipe.read, errPipe.read)) {} }
            var out = Sink(outPipe.read.fileDescriptor), err = Sink(errPipe.read.fileDescriptor)
            var chunk = [UInt8](repeating: 0, count: 65536)
            let deadline = DispatchTime.now() + timeout
            var timedOut = false, killAt: DispatchTime?, giveUpAt: DispatchTime?
            var looks = 0, ended = false
            while true {
                looks += 1
                if out.ended && err.ended {
                    // Both pipes are at their end, which poll would report at once, every time: a program
                    // that closed its output and works on, and any program in the moment between its end
                    // and the word of it. Nothing is left to read, so the wait is for the program alone,
                    // until the next moment something is to be done about it.
                    ended = exited.wait(timeout: killAt ?? giveUpAt ?? deadline) == .success
                } else {
                    // Up to a fiftieth of a second for something to read, then a look at the program. A pipe
                    // at its end is left out of the poll (a negative descriptor is passed over).
                    var fds = [pollfd(fd: out.ended ? -1 : out.fd, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: err.ended ? -1 : err.fd, events: Int16(POLLIN), revents: 0)]
                    _ = poll(&fds, 2, 20)
                    ended = exited.wait(timeout: .now()) == .success
                    out.take(&chunk)
                    err.take(&chunk)
                }
                if ended { break }
                if !timedOut, DispatchTime.now() >= deadline {
                    timedOut = true
                    process.terminate()
                    killAt = .now() + 1
                } else if let at = killAt, DispatchTime.now() >= at {
                    kill(process.processIdentifier, SIGKILL)
                    killAt = nil
                    giveUpAt = .now() + 1
                } else if let at = giveUpAt, DispatchTime.now() >= at {
                    // Killed a second ago and still no word of its end. On Linux Foundation gives that word
                    // only once every child the program left behind has ended too (measured: a shell killed
                    // while its `sleep 5` ran was reported five seconds later). The program itself is gone,
                    // a kill cannot be refused, so the answer goes back now.
                    break
                }
            }
            // The program has ended: all it wrote is in the pipes, and was taken just now or is here. A child
            // it left behind can hold the pipes open and go on writing; that is not the answer, so the last
            // look takes what is there and does not wait for the end of the pipe.
            out.take(&chunk)
            err.take(&chunk)
            // Closed here, not when the pipes are let go: on Linux Foundation keeps the process, and the
            // pipes with it, until a child the program left behind has ended. Until then these two
            // descriptors stayed open, and that child wrote into a pipe nobody read.
            try? outPipe.read.close()
            try? errPipe.read.close()
            looked?(looks)
            // Without the word of its end the status cannot be asked for; the kill's own number stands in.
            finish(Outcome(code: ended ? process.terminationStatus : SIGKILL, stdout: out.text, stderr: err.text, timedOut: timedOut,
                           truncated: out.dropped || err.dropped))
        }
    }

    /// A pipe whose two descriptors close on exec, so no other process the app starts while the program
    /// runs carries them along: a pane's shell, say, which would keep them for its whole life. Foundation's
    /// Pipe leaves them inheritable. The program itself gets the writing end as its output through a copy,
    /// which is not marked. The mark is set a moment after the pipe is made (the Mac has no call that does
    /// both at once, and Swift's Glibc does not show Linux's): a process started in that moment, between
    /// two calls, would still carry the pipe, where before any started while the program ran did.
    private static func closingPipe() -> (read: FileHandle, write: FileHandle)? {
        var fds: [Int32] = [-1, -1]
        guard pipe(&fds) == 0 else { return nil }
        _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
        return (FileHandle(fileDescriptor: fds[0], closeOnDealloc: true), FileHandle(fileDescriptor: fds[1], closeOnDealloc: true))
    }

    /// One end of a pipe, read without waiting: the first bytes are kept and the rest read and dropped, so
    /// the program never blocks on a full pipe.
    private struct Sink {
        let fd: Int32
        private var data = Data()
        private(set) var dropped = false
        /// The pipe is at its end: every writer has closed it. Known from a read that gave nothing, never
        /// from poll's word of a hang-up, after which there can still be bytes to take.
        private(set) var ended = false

        init(_ fd: Int32) {
            self.fd = fd
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        }

        /// What is in the pipe now, read into the caller's buffer. At most a megabyte in one call, so a
        /// child that never stops writing cannot hold the caller here.
        mutating func take(_ chunk: inout [UInt8]) {
            guard !ended else { return }
            for _ in 0..<16 {
                let n = read(fd, &chunk, chunk.count)
                if n < 0 && errno == EINTR { continue }
                if n == 0 { ended = true }
                guard n > 0 else { return }
                let room = Relay.maxOutputBytes - data.count
                if n > room { dropped = true }
                if room > 0 { data.append(contentsOf: chunk[0..<min(n, room)]) }
            }
        }

        var text: String { String(decoding: data, as: UTF8.self) }
    }
}
