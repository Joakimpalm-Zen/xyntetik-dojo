import Foundation
@testable import XHSCore

/// A program that a test starts and reads.
///
/// Started with the core's own launcher and never with Foundation's `Process`. On Linux, at the
/// toolchain these tests are built with, `Process.run()` lists the process's open files and reads past
/// the end of the directory buffer when there are more than some 1,350 of them; where the next page
/// is not mapped the whole test run dies (seen twice, once on a hosted runner). On macOS its
/// `waitUntilExit` can miss a program's end when asked from another thread than the one that started
/// it. The launcher starts the program in a session of its own with every other open file closed,
/// notices its end on a thread of its own, and can end it and all it started.
/// `NoFoundationProcessTests` keeps the tests to this.
enum TestProgram {
    /// Only the child opens the executable for writing. Concurrent tests can
    /// start long-lived children without inheriting a writer to this file.
    static func writeScript(_ script: String, to file: URL) throws {
        let written = try run("/bin/sh", ["-c", #"umask 077; printf '%s' "$1" > "$2""#, "fixture", script, file.path],
                              environment: ["PATH": "/usr/bin:/bin"])
        guard written.status == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    struct Ended {
        var status: Int32
        var out: Data
        var err: Data
        /// It ran longer than its limit and was ended.
        var stopped = false
        /// It closed its output and was not seen to end within ten seconds more.
        var unseen = false
        /// From its start to its end, measured where it ended.
        var seconds: TimeInterval = 0
        var text: String { String(decoding: out, as: UTF8.self) }
        var said: String { String(decoding: err, as: UTF8.self) }
    }

    /// Runs a program to its end and gives what it wrote. The calling thread waits; a test on the main
    /// actor, or one a bus has to answer meanwhile, calls it from a thread of its own.
    ///
    /// The launcher gives a program no folder and no input of its own. With either asked for, a
    /// one-line `sh` changes to the folder first, takes its input from a file, and becomes the
    /// program; with neither, the program is started as it is. A program that runs longer than `limit`
    /// is ended with all it started, and the result says so: a stuck program fails its check and does
    /// not hang the run.
    static func run(_ program: String, _ arguments: [String], environment: [String: String], input: Data? = nil,
                    directory: String? = nil, utility: Bool = false, limit: TimeInterval = 120) throws -> Ended {
        let began = Date()
        // What the program is to read stands in a file of its own, gone when the program has ended.
        var given: URL?
        if let input {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("test-input-\(UUID().uuidString)")
            try input.write(to: file)
            given = file
        }
        defer { if let given { try? FileManager.default.removeItem(at: given) } }
        let qos = utility ? QOS_CLASS_UTILITY : QOS_CLASS_DEFAULT
        let child: Launcher.Detached
        if directory == nil, given == nil {
            child = try Launcher.Detached(spawning: program, arguments, environment: environment, captureErrors: true, qos: qos)
        } else {
            child = try Launcher.Detached(spawning: "/bin/sh",
                                          ["-c", #"cd "$1" || exit 97; from="$2"; shift 2; exec "$@" < "$from""#, "sh",
                                           directory ?? ".", given?.path ?? "/dev/null", program] + arguments,
                                          environment: environment, captureErrors: true, qos: qos)
        }
        // Threads of this helper's own, not the shared dispatch queues: on a busy machine those queues
        // can be held for a long time by other tests, and a limit that waits for one of them is no limit.
        let stopped = Flag()
        let over = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            if over.wait(timeout: .now() + limit) == .timedOut {
                stopped.set()
                child.stop()
            }
        }
        // Both pipes are read to their ends, so a long answer cannot fill one.
        nonisolated(unsafe) var errData = Data()
        let done = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            errData = child.errorOutput?.readDataToEndOfFile() ?? Data()
            done.signal()
        }
        let outData = child.output.readDataToEndOfFile()
        done.wait()
        child.outputEnded()
        let code = child.exitCode(timeout: .now() + 10)
        over.signal()
        return Ended(status: stopped.isSet ? -1 : code ?? -1, out: outData, err: errData, stopped: stopped.isSet,
                     unseen: code == nil, seconds: Date().timeIntervalSince(began))
    }

    /// Starts a program that the test keeps running and ends itself. Its output is the launcher's pipe.
    static func start(_ program: String, _ arguments: [String], environment: [String: String]) throws -> Launcher.Detached {
        try Launcher.Detached(spawning: program, arguments, environment: environment)
    }

    /// Set from one thread and read from another.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }
}
