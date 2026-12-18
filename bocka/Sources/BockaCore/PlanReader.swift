import Foundation

/// What a window says when something was asked of it while a change was still under way, and so was
/// not taken. Said once the change is done and kept at the foot: said only while the change lasts, it
/// is gone before anyone has read it, in a moment for a plan on this machine and with the host's
/// answer for a plan on another. Both windows use these words.
public enum NotTaken {
    /// For a plan on this machine.
    public static let whileWritten = "What you did while the change before it was being written was not taken. Do it again."

    /// For a plan on another machine.
    public static func whileSent(to host: String) -> String {
        "What you did while the change before it was on its way to \(host) was not taken. Do it again."
    }
}

/// The lists a window shows that are worked out from the whole plan: what is ready, what waits on the
/// owner, the decisions in their order, what is claimed. Working them out looks at every item, so it
/// takes as long as the plan is large (some sixty milliseconds for four thousand items), and belongs
/// with the read, off the window's thread.
public struct PlanLists: @unchecked Sendable {
    public var ready = ReadyList()
    public var requests: [OwnerRequest] = []
    public var decisions: [DecisionGroup] = []
    public var claims: [Item] = []

    /// Count all projects in one pass alongside the other lists. A sidebar repaint
    /// should cost the number of projects, even if a hidden project is very large.
    public struct Totals: Sendable {
        public fileprivate(set) var total = 0, closed = 0, done = 0, reviewed = 0
        public var open: Int { total - closed }
    }
    private var counts: [String: Totals] = [:]
    public func totals(for project: String) -> Totals { counts[project] ?? Totals() }
    public private(set) var projects: [Item] = []
    /// What each project's outline and completed mirror list under each parent.
    public private(set) var outline = OutlineIndex()

    // A card can show its place even when a hold keeps it off the ready list.
    // Order the full queue once per read, alongside the other window lists.
    private var places: [String: (place: Int, of: Int)] = [:]
    public func queuePlace(_ id: String) -> (place: Int, of: Int)? { places[id] }

    public init() {}

    public init(_ store: Store) {
        ready = store.readyList()
        requests = store.ownerRequests()
        decisions = store.decisionQueue()
        claims = store.claims()
        projects = store.projects
        outline = OutlineIndex(store)
        let queue = store.priorityQueue()
        for (index, item) in queue.enumerated() where places[item.id] == nil {
            places[item.id] = (index + 1, queue.count)
        }
        for item in store.items where item.kind != .project {
            var count = counts[item.project] ?? Totals()
            count.total += 1
            if !item.status.isOpen { count.closed += 1 }
            if item.status == .done { count.done += 1 }
            if item.reviewed { count.reviewed += 1 }
            counts[item.project] = count
        }
    }
}

/// What a window needs of a plan to show it, read in one go: the plan itself, the lists worked out
/// from it, the end of its change log, where its claimed items are worked on, and the news since the
/// owner's last look.
public struct PlanRead: @unchecked Sendable {
    public var store: Store
    public var lists: PlanLists
    public var log: [LogEntry]
    public var places: [String: (claimant: String, place: ClaimPlace?)]
    public var overview: Overview

    public init(store: Store, lists: PlanLists? = nil, log: [LogEntry] = [], places: [String: (claimant: String, place: ClaimPlace?)] = [:],
                overview: Overview = Overview()) {
        self.store = store
        self.lists = lists ?? PlanLists(store)
        self.log = log
        self.places = places
        self.overview = overview
    }

    /// What stands beside a plan that is in hand already: the lists worked out from it, the end of the
    /// log, the claims' places and the news. For a window after a change of its own, where the change
    /// has read the plan and it must not be read again.
    public static func beside(_ store: Store, in dir: URL, since lastLook: String?) -> PlanRead {
        let news = ChangeLog.read(dir, since: lastLook, limit: lastLook == nil ? 100 : nil)
        return PlanRead(store: store, log: ChangeLog.read(dir, limit: logLimit), places: Live.places(dir),
                        overview: Overview(log: news, since: lastLook, store: store))
    }

    /// The most log entries a window keeps for its history.
    public static let logLimit = 500

    /// Reads the plan's files as they are now. This is the whole cost of showing a plan that grows
    /// with its size: every item file is read. `since` is the owner's last look, for the news.
    public static func now(_ dir: URL, since lastLook: String?) throws -> PlanRead {
        try now(dir, since: lastLook, keeper: nil)
    }

    /// The same, taking again what `keeper` kept of the files that did not change since its last read.
    public static func now(_ dir: URL, since lastLook: String?, keeper: ReadKeeper?) throws -> PlanRead {
        let store = try keeper?.load(dir) ?? Store.load(dir)
        let news = ChangeLog.read(dir, since: lastLook, limit: lastLook == nil ? 100 : nil)
        return PlanRead(store: store, log: ChangeLog.read(dir, limit: logLimit), places: Live.places(dir),
                        overview: Overview(log: news, since: lastLook, store: store))
    }
}

/// Reads a plan for a window, off the window's thread.
///
/// Reading a plan reads every item file, so it takes as long as the plan is large: a seventh of a
/// second for four thousand items. Done on a window's thread, at the open and again whenever anyone
/// changed a file, that is a window that does not answer for that long; inside another app's window
/// it is that app's thread. So the read is done here, on a thread of the reader's own, and the window
/// is handed the result to take and draw.
///
/// Everything that can make the plan on the screen out of date has a number, counted up in one row:
/// each read that is asked for, and each change the window makes itself (`changed()`). A result is
/// handed over only while its number is the newest, and the window asks once more as it takes it
/// (`isNewest`), since a newer number may have been given while the result was on its way to the
/// window's thread. So a read overtaken by a newer read is dropped, and a read that was asked for
/// before the window changed the plan can never land over that change.
///
/// A thread of its own and not a block on a shared queue: those run when one of the queue's threads is
/// free, and in an app with much going on that can be late by seconds.
public final class PlanReader: @unchecked Sendable {
    public typealias Deliver = @Sendable (_ number: Int, _ result: Result<PlanRead, Error>) -> Void

    private struct Request {
        var number: Int
        var dir: URL
        var since: String?
        var deliver: Deliver
    }

    /// What the reader's thread and its callers share. The thread holds this, not the reader, so that
    /// a reader nobody holds any more can tell its thread to end.
    private final class Shared: @unchecked Sendable {
        let lock = NSLock()
        let wake = DispatchSemaphore(value: 0)
        var newest = 0
        var waiting: Request?
        var running = false
        var ended = false
        let reading: @Sendable (URL, String?) throws -> PlanRead

        init(reading: @escaping @Sendable (URL, String?) throws -> PlanRead) { self.reading = reading }

        func isNewest(_ number: Int) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return number == newest
        }

        func run() {
            while true {
                wake.wait()
                lock.lock()
                let request = waiting
                waiting = nil
                let over = ended
                lock.unlock()
                if over { return }
                guard let request else { continue }
                // Overtaken before it began: not read at all.
                guard isNewest(request.number) else { continue }
                let result = Result { try reading(request.dir, request.since) }
                // Overtaken while it was read: dropped.
                guard isNewest(request.number) else { continue }
                request.deliver(request.number, result)
            }
        }
    }

    private let shared: Shared
    /// What each read kept for the next: the window's writes read through it too.
    public let keeper: ReadKeeper

    /// `reading` is how a plan is read; a test gives its own to hold a read where it wants it. Without
    /// one, each read takes again what the last kept of the files that did not change.
    public init(reading: (@Sendable (URL, String?) throws -> PlanRead)? = nil) {
        let keeper = ReadKeeper()
        self.keeper = keeper
        shared = Shared(reading: reading ?? { dir, since in try PlanRead.now(dir, since: since, keeper: keeper) })
    }

    deinit {
        shared.lock.lock()
        shared.ended = true
        shared.waiting = nil
        shared.lock.unlock()
        shared.wake.signal()
    }

    /// Asks for the plan in `dir` to be read, and returns at once with the request's number.
    /// `deliver` is called on the reader's own thread, with that number, and only if the number is
    /// still the newest when the read is done: the window takes it to its own thread and asks
    /// `isNewest` there before it uses the result. A request still waiting for an earlier read to end
    /// is replaced by this one and is never read.
    @discardableResult
    public func read(_ dir: URL, since lastLook: String?, deliver: @escaping Deliver) -> Int {
        shared.lock.lock()
        shared.newest += 1
        let number = shared.newest
        shared.waiting = Request(number: number, dir: dir, since: lastLook, deliver: deliver)
        let start = !shared.running
        shared.running = true
        shared.lock.unlock()
        if start {
            let shared = shared
            Thread.detachNewThread { shared.run() }
        }
        shared.wake.signal()
        return number
    }

    /// The window changed the plan itself, and shows that change: every read asked for until now is
    /// out of date and its result is dropped. Returns the change's number.
    @discardableResult
    public func changed() -> Int {
        shared.lock.lock()
        defer { shared.lock.unlock() }
        shared.newest += 1
        shared.waiting = nil
        return shared.newest
    }

    /// Whether `number` is the newest read or change. Asked on the window's thread as a result is
    /// taken there.
    public func isNewest(_ number: Int) -> Bool { shared.isNewest(number) }
}
