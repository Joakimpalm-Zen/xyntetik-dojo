import Foundation
import Testing
@testable import BockaCore

/// The copy another machine keeps of a plan: filled from the host's manifest, every file checked.
@Suite struct PlanCopyTests {
    /// A plan folder with a project, two items and a note, and the place of a copy of it.
    private final class Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-copy-\(UUID().uuidString)")
        var plan: URL { base.appendingPathComponent("plan") }
        var copy: PlanCopy { PlanCopy(dir: base.appendingPathComponent("copy")) }
        var mutator: Mutator
        lazy var host = PlanSnapshot(dir: plan, lockDirectory: base.appendingPathComponent("locks"))

        init() throws {
            try StoreFolder.create(at: base.appendingPathComponent("plan"), name: "Hosted")
            mutator = try Mutator(dir: base.appendingPathComponent("plan"), actor: "tester", lockDirectory: base.appendingPathComponent("locks"))
            try mutator.createProject("T", title: "Test")
            _ = try mutator.create(parent: "T", title: "One")
            _ = try mutator.create(parent: "T1", title: "Two")
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func fill(_ host: PlanHost? = nil) throws -> PlanCopy.Fill {
            try copy.fill(from: host ?? self.host, address: "ssh://host.example.org/plan", now: "2026-01-01T00:00:00Z")
        }
    }

    /// A host that counts what it is asked, and can spoil what it sends.
    private final class Watched: PlanHost {
        let inner: PlanHost
        var asked: [(path: String, from: Int)] = []
        var spoil: String?
        init(_ inner: PlanHost) { self.inner = inner }
        func token() throws -> String { try inner.token() }
        func manifest() throws -> PlanManifest { try inner.manifest() }
        func bytes(path: String, from: Int, count: Int) throws -> (data: Data, size: Int) {
            asked.append((path, from))
            var part = try inner.bytes(path: path, from: from, count: count)
            if path == spoil, !part.data.isEmpty { part.data[0] ^= 0xFF }
            return part
        }
    }

    @Test func aFilledCopyLoadsAsThePlanAndIsReadOnly() throws {
        let f = try Fixture()
        let fill = try f.fill()
        #expect(fill.fetched == fill.files && fill.files >= 5)
        let store = try Store.load(f.copy.dir)
        #expect(store.item("T1.1")?.title == "Two")
        #expect(store.name == "Hosted")
        #expect(store.isReadOnly)
        #expect(store.loadErrors.isEmpty)
        #expect(f.copy.state == PlanCopy.State(address: "ssh://host.example.org/plan", filled: "2026-01-01T00:00:00Z", token: try f.host.token()))
        #expect(!ChangeLog.read(f.copy.dir).isEmpty)
        // The host's own markers are not the plan: a host folder that can be edited stays so
        #expect(!(try Store.load(f.plan).isReadOnly))
    }

    @Test func aSecondFillFetchesOnlyWhatChangedAndRemovesWhatIsGone() throws {
        let f = try Fixture()
        _ = try f.fill()
        #expect(try f.fill() == PlanCopy.Fill(files: try f.host.manifest().files.count))
        try f.mutator.edit("T1", ItemEdit(title: "One, renamed"))
        _ = try f.mutator.create(parent: "T", title: "Three")
        try FileManager.default.removeItem(at: f.plan.appendingPathComponent("items/T/T1.1.md"))
        let watched = Watched(f.host)
        let fill = try f.fill(watched)
        #expect(Set(watched.asked.map(\.path)).subtracting(["items/T/T1.md", "items/T/T2.md"]).allSatisfy { $0.hasPrefix("log/") })
        #expect(fill.removed == 1)
        let store = try Store.load(f.copy.dir)
        #expect(store.item("T1")?.title == "One, renamed" && store.item("T2")?.title == "Three" && store.item("T1.1") == nil)
    }

    /// The copy's two times say what they are. "filled" is when something was last fetched or taken
    /// away; a fill that finds the copy as the host has it leaves that time and moves "checked". It once
    /// wrote "filled" at every fill, so a window opened three times on a plan nobody had changed showed
    /// three different times for the last fetch.
    @Test func aFillWithNothingToDoLeavesTheFetchsTimeAndNotesTheCheck() throws {
        let f = try Fixture()
        func fill(at now: String) throws -> PlanCopy.Fill {
            try f.copy.fill(from: f.host, address: "ssh://host.example.org/plan", now: now)
        }
        _ = try fill(at: "2026-01-01T08:00:00Z")
        #expect(f.copy.state?.filled == "2026-01-01T08:00:00Z" && f.copy.state?.checked == nil)
        // opened again, and again: nothing to fetch
        #expect(try fill(at: "2026-01-01T09:00:00Z").fetched == 0)
        #expect(try fill(at: "2026-01-01T10:00:00Z").fetched == 0)
        #expect(f.copy.state?.filled == "2026-01-01T08:00:00Z", "the last fetch was at eight")
        #expect(f.copy.state?.checked == "2026-01-01T10:00:00Z" && f.copy.state?.asOf == "2026-01-01T10:00:00Z")
        // something changed on the host: a fetch, and its time is the copy's again
        try f.mutator.edit("T1", ItemEdit(title: "One, renamed"))
        #expect(try fill(at: "2026-01-01T11:00:00Z").fetched > 0)
        #expect(f.copy.state?.filled == "2026-01-01T11:00:00Z" && f.copy.state?.checked == nil)
        // a file the host no longer has is taken away: that is a change of the copy too
        try FileManager.default.removeItem(at: f.plan.appendingPathComponent("items/T/T1.1.md"))
        #expect(try fill(at: "2026-01-01T12:00:00Z").removed == 1)
        #expect(f.copy.state?.filled == "2026-01-01T12:00:00Z" && f.copy.state?.checked == nil)
    }

    /// Where the host keeps its bocka is how the plan is reached, not which plan it is.
    @Test func theCopyOfAPlanIsOneHoweverItsHostIsReached() throws {
        let cache = URL(fileURLWithPath: "/cache")
        let plain = try RemotePlan("ssh://tester@host.example.org/srv/plan")
        let named = try RemotePlan("ssh://tester@host.example.org/srv/plan?bocka=/opt/bocka/bin/bocka")
        #expect(PlanCopy.folder(for: plain, cache: cache) == PlanCopy.folder(for: named, cache: cache))
        #expect(PlanCopy.folder(for: plain, cache: cache) == PlanCopy.folder(for: try RemotePlan("ssh://tester@host.example.org:22/srv/plan"), cache: cache))
        for other in ["ssh://tester@host.example.org/srv/other", "ssh://tester@other.example.org/srv/plan",
                      "ssh://someone@host.example.org/srv/plan", "ssh://tester@host.example.org:2222/srv/plan"] {
            #expect(PlanCopy.folder(for: plain, cache: cache) != PlanCopy.folder(for: try RemotePlan(other), cache: cache), "\(other)")
        }
    }

    /// What a fill says it fetched: the files by name, and a log that only grew by how much it grew.
    @Test func aFillNamesWhatItFetched() throws {
        let f = try Fixture()
        _ = try f.fill()
        #expect(try f.fill().summary.hasSuffix("0 fetched, 0 removed"))
        try f.mutator.edit("T1", ItemEdit(title: "Renamed"))
        let fill = try f.fill()
        #expect(fill.names.count == 2 && fill.names.contains("items/T/T1.md"))
        #expect(fill.names.contains { $0.hasPrefix("log/") && $0.contains(" grew by ") && $0.hasSuffix(" bytes") })
        #expect(fill.summary.contains("2 fetched, 0 removed (") && fill.summary.contains("items/T/T1.md"))
    }

    /// The one who waits for a fill hears how far it has come: of the files to fetch and of their bytes.
    @Test func aFillSaysHowFarItHasCome() throws {
        let f = try Fixture()
        var heard: [PlanCopy.Progress] = []
        let manifest = try f.host.manifest()
        _ = try f.copy.fill(from: f.host, address: "ssh://host.example.org/plan", now: "t") { heard.append($0) }
        let total = manifest.files.reduce(0) { $0 + $1.size }
        #expect(heard.first == PlanCopy.Progress(files: manifest.files.count, filesDone: 0, bytes: total, bytesDone: 0))
        #expect(heard.last == PlanCopy.Progress(files: manifest.files.count, filesDone: manifest.files.count, bytes: total, bytesDone: total))
        #expect(zip(heard, heard.dropFirst()).allSatisfy { $0.filesDone <= $1.filesDone && $0.bytesDone <= $1.bytesDone })
        // a fill with nothing to fetch says so at once
        heard = []
        _ = try f.copy.fill(from: f.host, address: "ssh://host.example.org/plan", now: "t") { heard.append($0) }
        #expect(heard == [PlanCopy.Progress()])
        #expect(PlanCopy.Progress(files: 1769, filesDone: 312, bytes: 216_000_000, bytesDone: 50_000_000).words == "312 of 1769 files, 48 of 206 MB")
    }

    @Test func theChangeLogIsFetchedFromWhereTheCopysEnds() throws {
        let f = try Fixture()
        _ = try f.fill()
        let log = try #require(try f.host.manifest().files.first { $0.path.hasPrefix("log/") })
        try f.mutator.edit("T1", ItemEdit(title: "Again"))
        let watched = Watched(f.host)
        _ = try f.fill(watched)
        #expect(watched.asked.filter { $0.path == log.path }.map(\.from) == [log.size])
        #expect(try Data(contentsOf: f.copy.dir.appendingPathComponent(log.path)) == Data(contentsOf: f.plan.appendingPathComponent(log.path)))
    }

    @Test func aLogThatIsNoLongerWhatTheCopyHasIsTakenWhole() throws {
        let f = try Fixture()
        _ = try f.fill()
        let log = try #require(try f.host.manifest().files.first { $0.path.hasPrefix("log/") })
        // rewritten on the host, longer than before and with another start
        let file = f.plan.appendingPathComponent(log.path)
        try Data((String(repeating: "x", count: log.size + 10) + "\n").utf8).write(to: file)
        let watched = Watched(PlanSnapshot(dir: f.plan, lockDirectory: f.base.appendingPathComponent("locks")))
        _ = try f.fill(watched)
        #expect(watched.asked.filter { $0.path == log.path }.map(\.from) == [log.size, 0])
        #expect(try Data(contentsOf: f.copy.dir.appendingPathComponent(log.path)) == Data(contentsOf: file))
    }

    @Test func aFileThatDoesNotCheckIsNotKeptAndTheCopyStaysAsItWas() throws {
        let f = try Fixture()
        _ = try f.fill()
        let state = f.copy.state
        try f.mutator.edit("T1", ItemEdit(title: "Changed on the host"))
        let watched = Watched(f.host)
        watched.spoil = "items/T/T1.md"
        #expect(throws: StoreError.self) { _ = try f.fill(watched) }
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "One")
        #expect(f.copy.state == state)
        // and the next fill, with nothing spoiled, fetches it
        watched.spoil = nil
        _ = try f.fill(watched)
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "Changed on the host")
    }

    @Test func aFillThatStoppedHalfWayIsNotTakenForAWholeOne() throws {
        let f = try Fixture()
        _ = try f.fill()
        // a file of the copy lost or cut short since: the manifest's word is not enough, its size is asked
        try Data("cut".utf8).write(to: f.copy.dir.appendingPathComponent("items/T/T1.md"))
        try FileManager.default.removeItem(at: f.copy.dir.appendingPathComponent("items/T/T1.1.md"))
        #expect(try f.fill().fetched == 2)
        #expect(try Store.load(f.copy.dir).item("T1.1")?.title == "Two")
    }

    @Test func theTokenMovesWithAWriteAndOnlyWithOne() throws {
        let f = try Fixture()
        let first = try f.host.token()
        #expect(try f.host.token() == first)
        #expect(try f.host.manifest().token == first)
        try f.mutator.edit("T1", ItemEdit(title: "Moved"))
        #expect(try f.host.token() != first)
    }

    /// A file rewritten where it is, by hand or by another tool: no log line, and the folder's time
    /// stays, since nothing was renamed into it. The token is from every file's own length and time.
    @Test func theTokenMovesWhenAFileIsRewrittenInPlaceOutsideBocka() throws {
        let f = try Fixture()
        _ = try f.fill()
        let first = try f.host.token()
        let file = f.plan.appendingPathComponent("items/T/T1.md")
        let folder = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.modificationDate] as? Date
        let text = try String(contentsOf: file, encoding: .utf8)
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data(text.replacingOccurrences(of: "One", with: "Uno").utf8))   // the same length, in place
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(2)], ofItemAtPath: file.path)
        #expect(try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)[.modificationDate] as? Date == folder)
        #expect(try f.host.token() != first)
        // and the fill that follows brings the copy to it
        #expect(try f.fill().fetched == 1)
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "Uno")
        // a file added by hand, and one removed, move it too
        let second = try f.host.token()
        try Data("---\nid: T9\n---\n".utf8).write(to: f.plan.appendingPathComponent("notes/by-hand.md"))
        let third = try f.host.token()
        #expect(third != second)
        try FileManager.default.removeItem(at: f.plan.appendingPathComponent("notes/by-hand.md"))
        #expect(try f.host.token() == second)
    }

    @Test func onlyFilesOfThePlanAreGivenOut() throws {
        let f = try Fixture()
        try Data("secret".utf8).write(to: f.base.appendingPathComponent("outside.txt"))
        try Data("hidden".utf8).write(to: f.plan.appendingPathComponent("items/T/.hidden.md"))
        try FileManager.default.createSymbolicLink(at: f.plan.appendingPathComponent("items/T/link.md"), withDestinationURL: f.base.appendingPathComponent("outside.txt"))
        for bad in ["../outside.txt", "/etc/hostname", "items/../../outside.txt", "items/T/.hidden.md", "items/T/link.md", "READONLY",
                    "import-report.md", "items", "items/T/missing.md", "log/../items/T/T1.md", ""] {
            #expect(throws: StoreError.self, "\(bad)") { _ = try f.host.bytes(path: bad, from: 0, count: 10) }
        }
        #expect(!(try f.host.manifest().files.contains { $0.path.contains("hidden") || $0.path.contains("link") }))
        #expect(try f.host.bytes(path: "items/T/T1.md", from: 0, count: 4).data.count == 4)
    }

    @Test func aHostThatNamesAFileOutsideThePlanIsRefused() throws {
        final class Lying: PlanHost {
            func token() throws -> String { "t" }
            func manifest() throws -> PlanManifest { PlanManifest(token: "t", files: [ManifestEntry(path: "../escaped.md", size: 1, sha256: "x")]) }
            func bytes(path: String, from: Int, count: Int) throws -> (data: Data, size: Int) { (Data("x".utf8), 1) }
        }
        let f = try Fixture()
        #expect(throws: StoreError.self) { _ = try f.fill(Lying()) }
        #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("escaped.md").path))
    }
}
