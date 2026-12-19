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
        // Resolve the private group at most once per request, only on a group-writable path.
        var exclusive: Bool?
        func privateGroup(_ gid: gid_t) -> Bool {
            guard gid == getgid() else { return false }
            if exclusive == nil { exclusive = ownsGroup(gid) }
            return exclusive == true
        }
        if let why = unsafePath(config.path, package: false, privateGroup: privateGroup) { return .failure(why) }
        guard let text = try? String(contentsOf: config, encoding: .utf8) else {
            return .failure("the relay config cannot be read")
        }
        let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return checkedProgram(path, privateGroup: privateGroup)
    }

    /// Also used when the desktop locates a suite command. Check every parent and link.
    static func checkedProgram(_ path: String, privateGroup: (gid_t) -> Bool = ownsGroup) -> Checked<String> {
        var info = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return .failure("the relay program must be an absolute path") }
        guard stat(path, &info) == 0 else { return .failure("no relay program at \(path)") }
        if info.st_uid == 0 && getuid() != 0 {
            if let why = unsafePath(path, package: true, privateGroup: privateGroup) { return .failure(why) }
        } else if info.st_uid != getuid() {
            return .failure("the relay program belongs to user \(info.st_uid), expected you or root")
        } else if let why = unsafe(info, "the relay program") { return .failure(why) }
        if info.st_uid == getuid(), let why = unsafePath(path, package: false, privateGroup: privateGroup) {
            return .failure(why)
        }
        guard info.st_mode & 0o111 != 0 else { return .failure("the relay program is not executable") }
        return .success(path)
    }

    static func unsafe(_ info: stat, _ what: String) -> String? {
        if info.st_mode & S_IFMT != S_IFREG { return "\(what) is not a regular file" }
        if info.st_uid != getuid() { return "\(what) belongs to another user" }
        if info.st_mode & 0o022 != 0 { return "\(what) is writable by others" }
        return nil
    }

    /// A package can install a link beside its executable. Check each
    /// directory on the way to the link and on the way to its target.
    /// Keep the configured name for exec, since it selects the relay mode.
    private static func unsafePath(_ path: String, package: Bool, privateGroup: (gid_t) -> Bool) -> String? {
        var pending = Array(path.components(separatedBy: "/").reversed())
        var folders = [String]()
        var links = 0
        var info = stat()
        guard lstat("/", &info) == 0 else { return "cannot check relay folder /" }
        if let why = unsafePackagePart(info, path: "/", folder: true) { return why }
        while let part = pending.popLast() {
            if part.isEmpty || part == "." { continue }
            if part == ".." {
                _ = folders.popLast()
                continue
            }
            let name = "/" + (folders + [part]).joined(separator: "/")
            guard lstat(name, &info) == 0 else { return "cannot check relay path \(name)" }
            if info.st_mode & S_IFMT == S_IFLNK {
                // A symlink's own mode bits are ignored. The containing
                // directory controls replacement of the link.
                guard info.st_uid == 0 || (!package && info.st_uid == getuid()) else {
                    return "relay link \(name) belongs to user \(info.st_uid)"
                }
                links += 1
                guard links <= 40, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: name) else {
                    return "cannot resolve relay link \(name)"
                }
                if target.hasPrefix("/") { folders.removeAll() }
                pending.append(contentsOf: target.components(separatedBy: "/").reversed())
                continue
            }
            if package {
                if let why = unsafePackagePart(info, path: name, folder: !pending.isEmpty) { return why }
            } else if !pending.isEmpty {
                if let why = unsafeFolder(info, path: name, privateGroup: privateGroup) { return why }
            } else {
                return unsafe(info, "relay file " + name)
            }
            if pending.isEmpty { return nil }
            folders.append(part)
        }
        return "the relay program is not a regular file"
    }

    static func unsafeFolder(_ info: stat, path: String, privateGroup: (gid_t) -> Bool) -> String? {
        let what = "relay folder " + path
        guard info.st_mode & S_IFMT == S_IFDIR else { return what + " is not a folder" }
        guard info.st_uid == 0 || info.st_uid == getuid() else { return what + " belongs to another user" }
        // In the system temporary directory only root or the next entry's owner
        // can replace that entry. The walk checks that owner, including for links.
        if info.st_uid == 0 && info.st_mode & 0o1000 != 0 { return nil }
        if info.st_mode & 0o002 != 0 { return what + " is writable by others" }
        if info.st_mode & 0o020 != 0 && !privateGroup(info.st_gid) {
            return what + " is writable by a shared group"
        }
        return nil
    }

    private static let membershipLock = NSLock()

    /// A user-private group has the user's name and no other members.
    /// The group record alone omits accounts with this group as their primary.
    static func ownsGroup(_ gid: gid_t) -> Bool {
        guard gid == getgid() else { return false }
        membershipLock.lock()
        defer { membershipLock.unlock() }
        var storage = [CChar](repeating: 0, count: 65536), record = group()
        var result: UnsafeMutablePointer<group>?
        let uid = getuid()
        return storage.withUnsafeMutableBufferPointer { buf in
            var account = passwd()
            var user: UnsafeMutablePointer<passwd>?
            guard getpwuid_r(uid, &account, buf.baseAddress!, buf.count, &user) == 0,
                  user != nil, let login = account.pw_name else { return false }
            let name = String(cString: login)
            guard getgrgid_r(gid, &record, buf.baseAddress!, buf.count, &result) == 0,
                  result != nil, let groupName = record.gr_name, String(cString: groupName) == name else { return false }
            var member = record.gr_mem
            while let entry = member?.pointee {
                if String(cString: entry) != name { return false }
                member = member?.advanced(by: 1)
            }
            setpwent()
            defer { endpwent() }
            var found = false
            while true {
                errno = 0
                guard let entry = getpwent() else { return found && (errno == 0 || errno == ENOENT) }
                if entry.pointee.pw_gid == gid {
                    guard entry.pointee.pw_uid == uid else { return false }
                    found = true
                }
            }
        }
    }

    static func unsafePackagePart(_ info: stat, path: String, folder: Bool) -> String? {
        let what = (folder ? "relay folder " : "relay program ") + path
        if info.st_uid != 0 { return "\(what) belongs to user \(info.st_uid), expected root" }
        if info.st_mode & 0o022 != 0 { return "\(what) is writable by group or others" }
        if info.st_mode & S_IFMT != (folder ? S_IFDIR : S_IFREG) {
            return folder ? "\(what) is not a folder" : "\(what) is not a regular file"
        }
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
        // A thread of the run's own, and not a block on the shared queue, which runs when one of that
        // queue's threads is free: with all of them taken the relay's program did not start.
        Thread.detachNewThread {
            let environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "RELAY_PANE": pane]
            let child: Launcher.Detached
            do {
                child = try Launcher.Detached(spawning: program, words, environment: environment, captureErrors: true)
            } catch let error as Launcher.Detached.SpawnError {
                finish(Outcome(code: 127, stdout: "", stderr: "\(String(cString: strerror(error.code)))\n", timedOut: false, truncated: false))
                return
            } catch {
                finish(Outcome(code: 127, stdout: "", stderr: "\(error)\n", timedOut: false, truncated: false))
                return
            }
            guard let errHandle = child.errorOutput else {
                child.stop()
                finish(Outcome(code: 127, stdout: "", stderr: "no stderr pipe for the relay program\n", timedOut: false, truncated: false))
                return
            }
            // The reading ends live as long as this block reads their descriptors.
            defer { withExtendedLifetime((child.output, errHandle)) {} }
            var out = Sink(child.output.fileDescriptor), err = Sink(errHandle.fileDescriptor)
            var chunk = [UInt8](repeating: 0, count: 65536)
            let deadline = DispatchTime.now() + timeout
            var timedOut = false, killAt: DispatchTime?
            var looks = 0, ended = false
            while true {
                looks += 1
                if out.ended && err.ended {
                    if ended {
                        // Past its time and the main program has exited, but a child in its session is still
                        // running: wait briefly for SIGTERM to end it before killAt sends SIGKILL.
                        Thread.sleep(forTimeInterval: 0.02)
                    } else {
                        // Both pipes are at their end, which poll would report at once, every time: a program
                        // that closed its output and works on, and any program in the moment between its end
                        // and the word of it. Nothing is left to read, so the wait is for the program alone,
                        // until the next moment something is to be done about it.
                        ended = child.waitForExit(timeout: killAt ?? deadline)
                    }
                } else {
                    // Up to a fiftieth of a second for something to read, then a look at the program. A pipe
                    // at its end is left out of the poll (a negative descriptor is passed over).
                    var fds = [pollfd(fd: out.ended ? -1 : out.fd, events: Int16(POLLIN), revents: 0),
                               pollfd(fd: err.ended ? -1 : err.fd, events: Int16(POLLIN), revents: 0)]
                    _ = poll(&fds, 2, 20)
                    if !ended { ended = child.waitForExit(timeout: .now()) }
                    out.take(&chunk)
                    err.take(&chunk)
                }
                if ended && (!timedOut || !child.hasSessionMembers()) { break }
                if !timedOut, DispatchTime.now() >= deadline {
                    timedOut = true
                    child.terminate()
                    killAt = .now() + 1
                } else if let at = killAt, DispatchTime.now() >= at {
                    break
                }
            }
            if timedOut {
                // End any remaining process in the program's session and reap the program.
                child.stop()
            } else {
                child.outputEnded()
            }
            let code = child.exitCode(timeout: .now() + 1) ?? (128 + SIGKILL)
            // The program has ended: all it wrote is in the pipes, and was taken just now or is here. A child
            // it left behind can hold the pipes open and go on writing; that is not the answer, so the last
            // look takes what is there and does not wait for the end of the pipe.
            out.take(&chunk)
            err.take(&chunk)
            // Closed here so any surviving child (from a normal exit, or one that left the session) sees a
            // closed pipe as soon as the answer goes back.
            try? child.output.close()
            try? errHandle.close()
            looked?(looks)
            finish(Outcome(code: code, stdout: out.text, stderr: err.text, timedOut: timedOut,
                           truncated: out.dropped || err.dropped))
        }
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
