import Foundation
import Testing
@testable import BockaCore

/// The reader that reads a plan for a window off the window's thread, and the order it keeps: a result
/// is used only while nothing newer, a read or a change of the window's own, has been numbered.
@Suite struct PlanReaderTests {
    /// What a reader handed over, in the order it did, for a test to wait on and look at.
    final class Taken: @unchecked Sendable {
        private let lock = NSLock()
        private var numbers: [Int] = []
        private var titles: [String?] = []
        private var threads: [Bool] = []
        private let arrived = DispatchSemaphore(value: 0)

        func take(_ number: Int, _ result: Result<PlanRead, Error>) {
            lock.lock()
            numbers.append(number)
            titles.append((try? result.get())?.store.item("T1")?.title)
            threads.append(Thread.isMainThread)
            lock.unlock()
            arrived.signal()
        }

        /// Waits for the next hand-over; false when none came in time.
        func next(within seconds: TimeInterval = 5) -> Bool { arrived.wait(timeout: .now() + seconds) == .success }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return numbers }
        var lastTitle: String? { lock.lock(); defer { lock.unlock() }; return titles.last ?? nil }
        var anyOnTheMainThread: Bool { lock.lock(); defer { lock.unlock() }; return threads.contains(true) }
    }

    /// A reading that a test holds: each read says it has begun and then waits to be let through.
    final class Held: @unchecked Sendable {
        let begun = DispatchSemaphore(value: 0)
        let through = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var count = 0
        var reads: Int { lock.lock(); defer { lock.unlock() }; return count }

        func read(_ dir: URL, _ since: String?) throws -> PlanRead {
            lock.lock()
            count += 1
            lock.unlock()
            begun.signal()
            through.wait()
            return try PlanRead.now(dir, since: since)
        }
    }

    private func plan() throws -> (dir: URL, mutator: Mutator) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-reader-\(UUID().uuidString)")
        try StoreFolder.create(at: dir, name: "t")
        var mutator = try Mutator(dir: dir, actor: "test")
        _ = try mutator.createProject("T", title: "Things")
        _ = try mutator.create(parent: "T", title: "First")
        return (dir, mutator)
    }

    /// The plan is read on a thread that is not the caller's, and the caller goes on at once: a read
    /// that takes half a second holds the one who asked for it no time at all.
    @Test func theCallerIsNotHeldAndTheReadComesFromAnotherThread() throws {
        let (dir, _) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = PlanReader(reading: { dir, since in
            Thread.sleep(forTimeInterval: 0.5)
            return try PlanRead.now(dir, since: since)
        })
        let taken = Taken()
        let asked = Date()
        let number = reader.read(dir, since: nil, deliver: taken.take)
        #expect(Date().timeIntervalSince(asked) < 0.1, "asking for a read held the caller")
        #expect(taken.next())
        #expect(taken.all == [number] && taken.lastTitle == "First" && !taken.anyOnTheMainThread)
        #expect(reader.isNewest(number))
    }

    /// A read overtaken by a newer one is dropped: one that was being read when a newer was asked for
    /// is not handed over, and one that was still waiting its turn is not read at all.
    @Test func aReadOvertakenByANewerOneIsDropped() throws {
        let (dir, _) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let held = Held()
        let reader = PlanReader(reading: held.read)
        let taken = Taken()
        let first = reader.read(dir, since: nil, deliver: taken.take)
        held.begun.wait()                       // the first is being read
        let second = reader.read(dir, since: nil, deliver: taken.take)
        let third = reader.read(dir, since: nil, deliver: taken.take)
        held.through.signal()                   // the first comes back, overtaken
        held.begun.wait()                       // the third is being read; the second never was
        held.through.signal()
        #expect(taken.next())
        #expect(taken.all == [third], "handed over: \(taken.all) of \(first), \(second), \(third)")
        #expect(held.reads == 2, "the read that was only waiting was read all the same")
        #expect(!taken.next(within: 0.3), "something more was handed over: \(taken.all)")
    }

    /// The order of what the user sees: a change made from the window is shown, and no read that was
    /// asked for before it can land over it. The read is under way when the window changes the plan;
    /// its result is what the files held before the change, and it is dropped. A read asked for after
    /// the change shows the change.
    @Test func aReadAskedForBeforeAChangeOfTheWindowsNeverLandsOverIt() throws {
        var (dir, mutator) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        // The read under way has read the files before the change: it holds the plan it read, and
        // only then waits.
        final class Old: @unchecked Sendable {
            let begun = DispatchSemaphore(value: 0)
            let through = DispatchSemaphore(value: 0)
            func read(_ dir: URL, _ since: String?) throws -> PlanRead {
                let read = try PlanRead.now(dir, since: since)
                begun.signal()
                through.wait()
                return read
            }
        }
        let old = Old()
        let reader = PlanReader(reading: old.read)
        let taken = Taken()
        let before = reader.read(dir, since: nil, deliver: taken.take)
        old.begun.wait()                        // it has read "First"
        // the window changes the plan and shows it: numbered like a read
        _ = try mutator.edit("T1", ItemEdit(title: "Changed from the window"))
        let change = reader.changed()
        #expect(change > before && !reader.isNewest(before) && reader.isNewest(change))
        old.through.signal()                    // the old read comes back with "First"
        #expect(!taken.next(within: 0.3), "a read from before the change was handed over: \(taken.all)")
        // the watcher sees the window's own write and asks again: that read shows the change
        let after = reader.read(dir, since: nil, deliver: taken.take)
        old.begun.wait()
        old.through.signal()
        #expect(taken.next())
        #expect(taken.all == [after] && taken.lastTitle == "Changed from the window")
    }

    /// The same order when the old result is already on its way to the window's thread as the change
    /// is made: the reader has handed it over, and the window asks once more as it takes it.
    @Test func aResultOnItsWayIsRefusedByTheWindowOnceAChangeHasBeenNumbered() throws {
        var (dir, mutator) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reader = PlanReader()
        let taken = Taken()
        let number = reader.read(dir, since: nil, deliver: taken.take)
        #expect(taken.next())                   // handed over, not yet taken by the window's thread
        _ = try mutator.edit("T1", ItemEdit(title: "Changed from the window"))
        reader.changed()
        #expect(!reader.isNewest(number), "the window would have taken a plan from before its own change")
    }

    /// A plan that cannot be read is handed over as the reason, not kept silent: the window says it.
    @Test func aPlanThatCannotBeReadIsHandedOverAsTheReason() throws {
        let nowhere = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-reader-none-\(UUID().uuidString)")
        let reader = PlanReader()
        let failed = DispatchSemaphore(value: 0)
        reader.read(nowhere, since: nil) { _, result in
            if case .failure = result { failed.signal() }
        }
        #expect(failed.wait(timeout: .now() + 5) == .success)
    }

    @Test func queuePositionsIncludeHeldItemsAndFollowThePlan() throws {
        var (dir, mutator) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try mutator.create(parent: "T", title: "Second")
        _ = try mutator.setPriority("T1", .end)
        _ = try mutator.setPriority("T2", .first)
        _ = try mutator.setHold("T2", "Later")
        let first = PlanLists(mutator.store)
        #expect(first.queuePlace("T2")?.place == 1)
        #expect(first.queuePlace("T1")?.place == 2)
        #expect(first.queuePlace("T1")?.of == 2)
        _ = try mutator.setPriority("T2", nil)
        let next = PlanLists(mutator.store)
        #expect(next.queuePlace("T2") == nil)
        #expect(next.queuePlace("T1")?.place == 1)
        #expect(next.queuePlace("T1")?.of == 1)
    }

    /// After a change of its own a window has the plan in hand, read by the change: what stands beside
    /// it (the lists, the log, the news) is worked out from that plan and the files are not read again.
    @Test func whatStandsBesideAPlanInHandIsWhatAReadWouldGive() throws {
        var (dir, mutator) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try mutator.create(parent: "T", title: "Second")
        let read = try PlanRead.now(dir, since: nil)
        let beside = PlanRead.beside(mutator.store, in: dir, since: nil)
        #expect(beside.store.items == read.store.items)
        #expect(beside.lists.ready == read.lists.ready && beside.lists.claims == read.lists.claims)
        #expect(beside.log == read.log && beside.overview == read.overview)
        #expect(beside.log.contains { $0.ids.contains("T2") })
    }

    /// The words for what was not taken read alike for a plan here and one on another machine, apart
    /// from the host's name.
    @Test func whatWasNotTakenReadsAlikeHereAndOnAnotherMachine() {
        #expect(NotTaken.whileWritten == "What you did while the change before it was being written was not taken. Do it again.")
        #expect(NotTaken.whileSent(to: "host.example.org")
                == "What you did while the change before it was on its way to host.example.org was not taken. Do it again.")
    }

    /// A window that starts from a plan read elsewhere, and takes a later read in place of reading it
    /// again, has the plan the files hold.
    @Test func aChangeObjectStartsFromAndTakesAPlanReadElsewhere() throws {
        var (dir, mutator) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        var window = Mutator(dir: dir, store: try PlanRead.now(dir, since: nil).store, actor: "window")
        #expect(window.store.item("T1")?.title == "First")
        _ = try mutator.edit("T1", ItemEdit(title: "Changed by another"))
        window.take(try PlanRead.now(dir, since: nil).store)
        #expect(window.store.item("T1")?.title == "Changed by another")
        // and it writes as one that read the plan itself
        _ = try window.edit("T1", ItemEdit(title: "Changed by the window"))
        #expect(try Store.load(dir).item("T1")?.title == "Changed by the window")
    }
}
