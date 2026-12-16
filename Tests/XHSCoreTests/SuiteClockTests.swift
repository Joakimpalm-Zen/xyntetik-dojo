import Foundation
import Testing

/// The run's own clock: for each of the three places where this process runs code that is handed to
/// it, the longest time it ran none, and when.
///
/// The tests of this package run in one process, hundreds at a time, and several of them fail together
/// on a small machine when that process goes quiet for most of a minute near its start: timers on the
/// main queue fire late, programs start late, and whatever waits on either gives up. A failed test says
/// only that it waited. This says what did not run, from when to when, so that the log of a run with
/// such a silence in it names the place, and the tests running through those seconds can be read off
/// the same log.
///
/// The three places: the main queue, which the main actor and the bus's timers on macOS use; the
/// shared dispatch queue; and the pool of threads the language runs async functions on. A thread of
/// the clock's own asks each of them, twenty times a second, to run one small block, and notes how
/// long each block waited. One question at a time for each place, so a long wait is one wait and not a
/// row of them.
///
/// It says a line at once whenever a place has just run again after five seconds or more, and one line
/// for the whole run at the end. The clock begins with the first test that looks at it, which is the
/// one below; its times are counted from then.
enum SuiteClock {
    final class Place: @unchecked Sendable {
        let name: String
        private let lock = NSLock()
        private var asked: Date?
        private var longest: TimeInterval = 0
        private var longestFrom: TimeInterval = 0

        init(_ name: String) { self.name = name }

        /// For the clock's thread: true when no question is waiting here, and one is noted as sent now.
        func ask(_ now: Date) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard asked == nil else { return false }
            asked = now
            return true
        }

        /// Run by the place itself: the question has been answered.
        func answered() {
            let now = Date()
            lock.lock()
            let sent = asked ?? now
            asked = nil
            let waited = now.timeIntervalSince(sent)
            let from = sent.timeIntervalSince(SuiteClock.began)
            let record = waited > longest
            if record {
                longest = waited
                longestFrom = from
            }
            lock.unlock()
            if waited >= 5 {
                SuiteClock.say("suite clock: \(name) ran nothing for \(SuiteClock.seconds(waited)) s, from "
                               + "\(SuiteClock.seconds(from)) to \(SuiteClock.seconds(from + waited)) s on the run's clock")
            }
        }

        /// How long the question now waiting has waited; nil when none is.
        var waiting: TimeInterval? {
            lock.lock()
            defer { lock.unlock() }
            return asked.map { Date().timeIntervalSince($0) }
        }

        /// The longest wait so far. A question still waiting counts for as long as it has waited.
        var summary: String {
            lock.lock()
            defer { lock.unlock() }
            var waited = longest, from = longestFrom
            if let asked {
                let still = Date().timeIntervalSince(asked)
                if still > waited {
                    waited = still
                    from = asked.timeIntervalSince(SuiteClock.began)
                }
            }
            return "\(name) ran nothing for at most \(SuiteClock.seconds(waited)) s (from \(SuiteClock.seconds(from)) "
                + "to \(SuiteClock.seconds(from + waited)) s)"
        }
    }

    static let began = Date()
    static let mainQueue = Place("the main queue")
    static let sharedQueue = Place("the shared queue")
    static let pool = Place("the language's pool of threads")

    static func seconds(_ time: TimeInterval) -> String { String(format: "%.1f", time) }

    static func say(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Starts the clock, once.
    static let running: Bool = {
        _ = began
        Thread.detachNewThread {
            var looked = 0
            while true {
                let now = Date()
                if mainQueue.ask(now) { DispatchQueue.main.async { SuiteClock.mainQueue.answered() } }
                if sharedQueue.ask(now) { DispatchQueue.global().async { SuiteClock.sharedQueue.answered() } }
                if pool.ask(now) { Task.detached { SuiteClock.pool.answered() } }
                // While the main queue is silent: what its thread is doing, looked at from outside, at ten
                // seconds into a silence and again at twenty-five. That is the answer a failed test cannot give.
                if let silent = mainQueue.waiting, silent >= (looked == 0 ? 10 : 25), looked < 2 {
                    looked += 1
                    lookAtTheMainThread(silentFor: silent)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
        atexit {
            SuiteClock.say("suite clock, the whole run: " + SuiteClock.mainQueue.summary + "; " + SuiteClock.sharedQueue.summary
                           + "; " + SuiteClock.pool.summary)
        }
        return true
    }()
}

extension SuiteClock {
    /// Says what the main thread is doing now, in the run's output: its call stack, taken by the
    /// system's own tool for looking at a running program. On macOS, where the long silences are; a
    /// machine without the tool says so once.
    static func lookAtTheMainThread(silentFor seconds: TimeInterval) {
        let tool = "/usr/bin/sample"
        guard FileManager.default.isExecutableFile(atPath: tool) else {
            say("suite clock: the main queue has run nothing for \(SuiteClock.seconds(seconds)) s; no \(tool) here to look at its thread")
            return
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("suite-clock-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: file) }
        let pid = ProcessInfo.processInfo.processIdentifier
        let ran = try? TestProgram.run(tool, ["\(pid)", "2", "-file", file.path], environment: ["PATH": "/usr/bin:/bin"], limit: 40)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            say("suite clock: the main queue has run nothing for \(SuiteClock.seconds(seconds)) s; the look at its thread gave nothing "
                + "(status \(ran?.status ?? -9): \((ran?.said ?? "").prefix(300)))")
            return
        }
        // The tool lists every thread under a heading of its own ("<count> Thread_<id> ..."); the main
        // one names the main queue in its heading. Its lines run up to the next thread's heading.
        var lines: [Substring] = []
        var inMain = false
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let words = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            let heading = words.count >= 2 && words[0].allSatisfy(\.isNumber) && words[1].hasPrefix("Thread_")
            if heading {
                if inMain { break }
                inMain = line.contains("main-thread")
            }
            if inMain { lines.append(line) }
        }
        say("suite clock: the main queue has run nothing for \(SuiteClock.seconds(seconds)) s. Its thread, as the system's sample "
            + "of two seconds shows it (the first 70 lines):")
        for line in lines.prefix(70) { say("suite clock |   " + line.prefix(220)) }
        if lines.isEmpty { say("suite clock |   (no main thread found in the sample; its first lines: " + text.prefix(400) + ")") }
    }
}

@Suite struct SuiteClockTests {
    /// Starts the run's clock. What the clock finds is said in the run's output, not judged here: this
    /// is a measure and not a bound.
    @Test func theRunsOwnClockIsRunning() {
        #expect(SuiteClock.running)
    }
}
