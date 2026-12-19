import Foundation
import Testing
@testable import BockaCore

/// A linked item for a host app: the display fields of one item, from the plan in memory or, for a plan no window
/// has open, from its folder or this machine's copy of it, and never from the host.
@Suite struct LinkedItemTests {
    private static let address = "ssh://host.example.org/plan"

    /// A plan with a project and two items, one archived id, and the cache a copy of it would be in.
    private final class Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-linked-\(UUID().uuidString)")
        var plan: URL { base.appendingPathComponent("plan") }
        var cache: URL { base.appendingPathComponent("cache") }
        var locks: URL { base.appendingPathComponent("locks") }
        var mutator: Mutator

        init() throws {
            try StoreFolder.create(at: base.appendingPathComponent("plan"), name: "Linked")
            mutator = try Mutator(dir: base.appendingPathComponent("plan"), actor: "tester", lockDirectory: base.appendingPathComponent("locks"))
            try mutator.createProject("T", title: "Test")
            _ = try mutator.create(parent: "T", title: "One")
            _ = try mutator.create(parent: "T1", title: "Two")
            try "OLD1: archive/2026.md\n".write(to: plan.appendingPathComponent(RetiredIDs.fileName), atomically: true, encoding: .utf8)
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        var copy: PlanCopy { PlanCopy(dir: PlanCopy.folder(for: try! RemotePlan(LinkedItemTests.address), cache: cache)) }

        func fill() throws {
            try copy.fill(from: PlanSnapshot(dir: plan, lockDirectory: locks), address: LinkedItemTests.address, now: "2026-01-01T00:00:00Z")
        }

        func read(_ store: String, _ id: String, files: FileAvailability = SystemFileAvailability()) -> LinkedItemLookup {
            LinkedItemLookup.read(store: store, id: id, cache: cache, environment: [:], files: files)
        }

        /// Every file and folder under the fixture, with what it holds, to see that a read changed nothing.
        func everything() -> [String: Data] {
            var all: [String: Data] = [:]
            let walker = FileManager.default.enumerator(atPath: base.path)
            while let name = walker?.nextObject() as? String {
                all[name] = FileManager.default.contents(atPath: base.appendingPathComponent(name).path) ?? Data()
            }
            return all
        }
    }

    @Test func theDisplayFieldsAreTheItemsAsThePlanHasThem() throws {
        let f = try Fixture()
        _ = try f.mutator.setStatus("T1.1", .done, note: "merged after review", evidence: ["pr:42", "commit:abcdef1"])
        _ = try f.mutator.create(parent: "T", title: "Three")
        _ = try f.mutator.claim("T2", as: "deshi-1")
        _ = try f.mutator.setOwnerDecision("T1", "Ship it now?", options: [OwnerOption("Yes", why: "it is ready"), OwnerOption("Wait")])
        _ = try f.mutator.setHold("T1", "waiting for the owner")
        guard case .item(let two, .plan) = f.read(f.plan.path, "T1.1") else { Issue.record("no item"); return }
        #expect((two.id, two.title, two.status, two.statusNote) == ("T1.1", "Two", .done, "merged after review"))
        #expect(two.closed != nil)
        #expect(two.claim == nil, "a done item holds no claim")
        #expect(two.evidence == ["pr:42", "commit:abcdef1"])
        #expect(two.question == nil && two.hold == nil)
        guard case .item(let one, .plan) = f.read(f.plan.path, "T1") else { Issue.record("no item"); return }
        #expect(one.question?.decision == "Ship it now?")
        #expect(one.question?.options == [OwnerOption("Yes", why: "it is ready"), OwnerOption("Wait")])
        #expect(one.hold == "waiting for the owner" && one.evidence.isEmpty && one.claim == nil)
        guard case .item(let three, .plan) = f.read(f.plan.path, "T2") else { Issue.record("no item"); return }
        #expect(three.claim?.by == "deshi-1" && three.claim?.on != nil && three.status == .open)
        // The same as the plan in memory gives.
        let store = try Store.load(f.plan)
        #expect(LinkedItemLookup.find("T1.1", in: store, source: .plan) == f.read(f.plan.path, "T1.1"))
    }

    @Test func missingRetiredAndAPlanThatDidNotLoadWholeAreToldApart() throws {
        let f = try Fixture()
        #expect(f.read(f.plan.path, "T9") == .missing)
        #expect(f.read(f.plan.path, "OLD1") == .retired)
        // A file that does not load: what is there is still said, what is not cannot be called missing.
        try "not front matter".write(to: f.plan.appendingPathComponent("items/T/T1.md"), atomically: true, encoding: .utf8)
        guard case .item = f.read(f.plan.path, "T1.1") else { Issue.record("the item that loaded is not shown"); return }
        guard case .unavailable = f.read(f.plan.path, "T1") else { Issue.record("a broken file read as missing"); return }
        guard case .unavailable = f.read(f.plan.path, "T9") else { Issue.record("a plan that did not load whole said missing"); return }
        for address in ["relative/plan", "", f.base.appendingPathComponent("nowhere").path] {
            guard case .unavailable = f.read(address, "T1") else { Issue.record("\(address) gave an answer"); continue }
        }
    }

    @Test func aFileInTheCloudIsNeitherAskedForNorTakenAsMissing() throws {
        let f = try Fixture()
        /// Says that one item's file is not on this machine, and counts what it is asked to bring down.
        final class Cloud: FileAvailability, @unchecked Sendable {
            let away: String
            var asked = 0
            init(_ away: String) { self.away = away }
            func isLocal(_ url: URL) -> Bool { !url.path.hasSuffix(away) }
            func requestDownload(_ url: URL) throws { asked += 1 }
        }
        let cloud = Cloud("items/T/T1.1.md")
        guard case .unavailable = f.read(f.plan.path, "T1.1", files: cloud) else { Issue.record("a file in the cloud read as missing"); return }
        guard case .item = f.read(f.plan.path, "T1", files: cloud) else { Issue.record("the file that is here is not shown"); return }
        #expect(cloud.asked == 0)
    }

    @Test func aPlanOnAnotherMachineIsReadFromItsCopyAndNeverFromTheHost() throws {
        let f = try Fixture()
        // No copy: nothing is said, and no folder is made for one.
        guard case .unavailable = f.read(Self.address, "T1") else { Issue.record("an answer without a copy"); return }
        #expect(!FileManager.default.fileExists(atPath: f.cache.path))
        try f.fill()
        #expect(f.read(Self.address, "T1.1") == .item(LinkedItem(try Store.load(f.plan).item("T1.1")!), .copy(asOf: "2026-01-01T00:00:00Z", hostAway: nil)))
        // How the host's bocka is reached is no part of which plan it is.
        guard case .item = f.read(Self.address + "?bocka=/usr/local/bin/bocka", "T1.1") else { Issue.record("the same plan"); return }
        #expect(f.read(Self.address, "OLD1") == .retired)
        #expect(f.read(Self.address, "T9") == .missing)
        for other in ["ssh://other.example.org/plan", "ssh://host.example.org/elsewhere", "ssh://me@host.example.org/plan"] {
            guard case .unavailable = f.read(other, "T1") else { Issue.record("\(other) read another plan's copy"); continue }
        }
        // A change on the host is not seen until a fill brings it: the copy is what was filled.
        _ = try f.mutator.setStatus("T1.1", .done, evidence: ["test:suite"])
        guard case .item(let before, _) = f.read(Self.address, "T1.1") else { Issue.record("no item"); return }
        #expect(before.status == .open)
        try f.fill()
        guard case .item(let after, _) = f.read(Self.address, "T1.1") else { Issue.record("no item"); return }
        #expect(after.status == .done && after.evidence == ["test:suite"])
    }

    @Test func aCopyThatIsNotWholeSaysNothing() throws {
        let f = try Fixture()
        try f.fill()
        let item = f.copy.dir.appendingPathComponent("items/T/T1.1.md")
        let whole = try Data(contentsOf: item)
        func says() -> Bool { if case .item = f.read(Self.address, "T1.1") { return true } else { return false } }
        #expect(says())
        // A fill under way: a file changed before the manifest.
        try (String(decoding: whole, as: UTF8.self).replacingOccurrences(of: "status: open", with: "status: done")).write(to: item, atomically: true, encoding: .utf8)
        #expect(!says())
        try whole.write(to: item)
        #expect(says())
        // A file the manifest does not vouch for.
        let extra = f.copy.dir.appendingPathComponent("items/T/T1.2.md")
        try String(decoding: whole, as: UTF8.self).replacingOccurrences(of: "id: T1.1", with: "id: T1.2").write(to: extra, atomically: true, encoding: .utf8)
        #expect(!says())
        try FileManager.default.removeItem(at: extra)
        #expect(says())
        // No manifest, or a state of another fill.
        let manifest = f.copy.dir.appendingPathComponent(PlanCopy.manifestFile)
        let kept = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: manifest)
        #expect(!says())
        try kept.write(to: manifest)
        var state = try #require(f.copy.state)
        state.token = "another"
        try JSONEncoder().encode(state).write(to: f.copy.dir.appendingPathComponent(PlanCopy.stateFile))
        #expect(!says())
    }

    @Test func aReadChangesNothing() throws {
        let f = try Fixture()
        try f.fill()
        let before = f.everything()
        for (store, id) in [(f.plan.path, "T1.1"), (f.plan.path, "T9"), (Self.address, "T1"), ("ssh://nobody.example.org/x", "T1")] {
            _ = f.read(store, id)
        }
        #expect(f.everything() == before)
    }
}
