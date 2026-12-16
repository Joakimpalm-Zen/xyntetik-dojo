#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import BockaCore

/// A writable store on disk, built from an invented plan. Removed when the test ends.
private final class Fixture {
    let dir: URL
    var mutator: Mutator

    init(_ plan: String = Fixture.plan, retired: String = "") throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        try importing(plan).write(to: dir)
        try FileManager.default.removeItem(at: dir.appendingPathComponent(StoreMarker.readOnly))
        if !retired.isEmpty { try Data(retired.utf8).write(to: dir.appendingPathComponent(RetiredIDs.fileName)) }
        mutator = try testMutator(dir: dir, today: { "2026-11-05" })
    }

    deinit { try? FileManager.default.removeItem(at: dir) }

    static let plan = """
    ## R1 - One

    - [ ] **R1.1 Alpha** (M).
      - [ ] R1.1.1 Task one.
      - [ ] R1.1.2 Task two.
    - [ ] **R1.2 Beta** naming R9.3.
    - [ ] **R1.3 Gamma**

    ## R2 - Two

    - [ ] **R2.1 Delta**

    ## S1 - Three

    - [ ] **S1.1 Epsilon**

    """

    var store: Store { mutator.store }
    func item(_ id: String) -> Item { store.item(id)! }
    func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path) }

    func snapshot() throws -> [String: Data] {
        var files: [String: Data] = [:]
        let root = dir.path
        for case let path as String in FileManager.default.enumerator(atPath: root)! where path.hasSuffix(".md") {
            files[path] = try Data(contentsOf: URL(fileURLWithPath: root).appendingPathComponent(path))
        }
        return files
    }

    /// Another writer touching a file behind the mutator's back.
    func touch(_ id: String) throws {
        let url = dir.appendingPathComponent(store.path(of: item(id)))
        var bytes = try Data(contentsOf: url)
        bytes.append(contentsOf: Array("edited elsewhere\n".utf8))
        try bytes.write(to: url)
    }
}

extension Mutator {
    /// True when the change set still undoes cleanly, then redoes.
    mutating func check(undoing set: ChangeSet) throws -> Bool {
        try undo(set)
        try redo(set)
        return true
    }
}

private func refused(_ text: String? = nil, _ body: () throws -> Void, sourceLocation: SourceLocation = #_sourceLocation) {
    do {
        try body()
        Issue.record("expected a refusal", sourceLocation: sourceLocation)
    } catch MutationError.refused(let reason) {
        if let text { #expect(reason.contains(text), sourceLocation: sourceLocation) }
    } catch {
        Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
    }
}

@Suite struct MutatorStatusTests {
    @Test func doneSetsClosedAndLeavingDoneClearsIt() throws {
        let f = try Fixture()
        let set = try f.mutator.setStatus("R1.1", .done)
        #expect(f.item("R1.1").status == .done)
        #expect(f.item("R1.1").closed == "2026-11-05")
        #expect(set.changes.map(\.path) == ["items/R/R1.1.md"])
        try f.mutator.setStatus("R1.1", .open)
        #expect(f.item("R1.1").closed == nil)
    }

    @Test func checkingAParentNeverChangesItsChildren() throws {
        let f = try Fixture()
        let set = try f.mutator.setStatus("R1.1", .done)
        #expect(set.changes.count == 1)
        #expect(f.item("R1.1.1").status == .open)
    }

    @Test(arguments: [ItemStatus.partial, .declined, .deferred, .killed])
    func aNoteIsRequired(status: ItemStatus) throws {
        let f = try Fixture()
        refused("needs a note") { try f.mutator.setStatus("R1.1", status) }
        refused("needs a note") { try f.mutator.setStatus("R1.1", status, note: "   ") }
        try f.mutator.setStatus("R1.1", status, note: "  the rest  ")
        #expect(f.item("R1.1").statusNote == "the rest")
        #expect(f.store.check().errors.isEmpty)
    }

    @Test func goingBackToOpenClearsTheNoteAndAnOpenNoteOrTwoLineNoteIsRefused() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.1", .deferred, note: "later")
        try f.mutator.setStatus("R1.1", .open)
        #expect(f.item("R1.1").statusNote == nil)
        refused("no note") { try f.mutator.setStatus("R1.1", .open, note: "x") }
        refused("one line") { try f.mutator.setStatus("R1.1", .killed, note: "a\nb") }
    }

    @Test func aSecondDoneKeepsTheDateAndChangesNothing() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.1", .done)
        var again = try testMutator(dir: f.dir, today: { "2027-01-01" })
        #expect(try again.setStatus("R1.1", .done).isEmpty)
        #expect(again.store.item("R1.1")?.closed == "2026-11-05")
    }

    @Test func aMissingItemOrAProjectIsRefused() throws {
        let f = try Fixture()
        refused("no item") { try f.mutator.setStatus("R9", .done) }
        refused("project") { try f.mutator.setStatus("R", .done) }
    }
}

@Suite struct MutatorOrderTests {
    @Test func theMidpointChangesOneFile() throws {
        let f = try Fixture()
        let set = try f.mutator.reorder("R1.3", .before("R1.2"))
        #expect(set.changes.map(\.path) == ["items/R/R1.3.md"])
        #expect(f.item("R1.3").rank == 15)
        #expect(f.store.children(of: "R1").map(\.id) == ["R1.1", "R1.3", "R1.2"])
    }

    @Test func theFirstAndLastPlacesWork() throws {
        let f = try Fixture()
        try f.mutator.reorder("R1.3", .before("R1.1"))
        #expect(f.item("R1.3").rank == 5)
        try f.mutator.reorder("R1.1", .after("R1.2"))
        #expect(f.item("R1.1").rank == 30)
        #expect(f.store.children(of: "R1").map(\.id) == ["R1.3", "R1.2", "R1.1"])
    }

    @Test func noGapRenumbersTheSiblings() throws {
        let f = try Fixture()
        // Halve the gap until none is left: 15, 12, 11, then a renumber.
        try f.mutator.reorder("R1.3", .after("R1.1"))
        #expect(f.item("R1.3").rank == 15)
        try f.mutator.reorder("R1.2", .after("R1.1"))
        #expect(f.item("R1.2").rank == 12)
        try f.mutator.reorder("R1.3", .after("R1.1"))
        #expect(f.item("R1.3").rank == 11)
        let set = try f.mutator.reorder("R1.2", .after("R1.1"))
        #expect(f.store.children(of: "R1").map(\.id) == ["R1.1", "R1.2", "R1.3"])
        #expect(f.store.children(of: "R1").map(\.rank) == [10, 20, 30])
        #expect(set.changes.count == 2)
    }

    @Test func staysInPlaceChangesNothing() throws {
        let f = try Fixture()
        #expect(try f.mutator.reorder("R1.2", .after("R1.1")).isEmpty)
        #expect(try f.mutator.reorder("R1.2", .before("R1.3")).isEmpty)
    }

    @Test func aStrangerOrItselfIsRefused() throws {
        let f = try Fixture()
        refused("not a sibling") { try f.mutator.reorder("R1.2", .before("R2.1")) }
        refused("itself") { try f.mutator.reorder("R1.2", .before("R1.2")) }
    }

    @Test func aMoveChangesParentAndNeverTheID() throws {
        let f = try Fixture()
        let set = try f.mutator.move("R1.2", parent: "R2")
        let moved = f.item("R1.2")
        #expect(moved.parent == "R2")
        #expect(moved.rank == 20)
        #expect(set.changes.map(\.path) == ["items/R/R1.2.md"])
    }

    @Test func aMoveTakesAPosition() throws {
        let f = try Fixture()
        try f.mutator.move("R1.2", parent: "R2", .before("R2.1"))
        #expect(f.store.children(of: "R2").map(\.id) == ["R1.2", "R2.1"])
    }

    @Test func aMoveAcrossProjectsMovesTheFilesOfTheWholeSubtree() throws {
        let f = try Fixture()
        let set = try f.mutator.move("R1.1", parent: "S1")
        #expect(f.item("R1.1").project == "S")
        #expect(f.item("R1.1.2").project == "S")
        #expect(f.item("R1.1.1").parent == "R1.1")
        #expect(f.exists("items/S/R1.1.1.md"))
        #expect(!f.exists("items/R/R1.1.1.md"))
        #expect(set.changes.count == 6)
        #expect(f.store.check().errors.isEmpty)
    }

    @Test func aSegmentMovesBetweenProjects() throws {
        let f = try Fixture()
        try f.mutator.createProject("D", title: "Empty")
        try f.mutator.move("R2", parent: "D")
        #expect(f.item("R2").project == "D")
        #expect(f.item("R2.1").project == "D")
        #expect(f.exists("items/D/R2.1.md"))
    }

    @Test func theKindRulesAreEnforced() throws {
        let f = try Fixture()
        refused("cannot go under") { try f.mutator.move("R2", parent: "R1") }
        refused("cannot go under") { try f.mutator.move("R1.1", parent: "R") }
        refused("cannot go under") { try f.mutator.move("R1.1", parent: "R1.2") }
        refused("cannot go under") { try f.mutator.move("R1.1.1", parent: "R2") }
        try f.mutator.move("R1.1.1", parent: "R1.2")
        try f.mutator.move("R1.1.2", parent: "R1.1.1")
        #expect(f.item("R1.1.2").parent == "R1.1.1")
    }

    @Test func aMoveIntoItsOwnSubtreeIsRefused() throws {
        let f = try Fixture()
        refused("inside") { try f.mutator.move("R1.1.1", parent: "R1.1.1") }
        try f.mutator.move("R1.1.2", parent: "R1.1.1")
        refused("inside") { try f.mutator.move("R1.1.1", parent: "R1.1.2") }
    }

    @Test func anImportedItemThatBreaksTheKindRulesCanStillBeReordered() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] **S3.9 Under the project.**\n\n## S1 - Three\n")
        #expect(f.item("S3.9").parent == "S")
        try f.mutator.move("S3.9", parent: "S", .after("S1"))
        #expect(f.store.children(of: "S").map(\.id) == ["S1", "S3.9"])
        try f.mutator.reorder("S3.9", .before("S1"))
        #expect(f.store.children(of: "S").map(\.id) == ["S3.9", "S1"])
    }

    @Test func aMoveToAMissingParentOrBesideAStrangerIsRefused() throws {
        let f = try Fixture()
        refused("no item") { try f.mutator.move("R1.1", parent: "R7") }
        refused("not a sibling") { try f.mutator.move("R1.2", parent: "R2", .after("R1.1")) }
    }
}

@Suite struct MutatorCreateTests {
    @Test func theKindComesFromTheParentAndTheItemIsReviewed() throws {
        let f = try Fixture()
        #expect(try f.mutator.create(parent: "S", title: "Seg").createdID == "S2")
        #expect(f.item("S2").kind == .segment)
        #expect(try f.mutator.create(parent: "S2", title: "Cat", size: "S").createdID == "S2.1")
        #expect(f.item("S2.1").kind == .category)
        #expect(f.item("S2.1").size == "S")
        #expect(try f.mutator.create(parent: "S2.1", title: "Task").createdID == "S2.1.1")
        #expect(f.item("S2.1.1").kind == .assignment)
        #expect(try f.mutator.create(parent: "S2.1.1", title: "Deeper").createdID == "S2.1.1.1")
        #expect(f.item("S2.1.1.1").kind == .assignment)
        #expect(f.item("S2").reviewed)
        #expect(f.store.check().errors.isEmpty)
    }

    @Test func anEmptyProjectGetsItsFirstSegment() throws {
        let f = try Fixture()
        try f.mutator.createProject("D", title: "Empty")
        #expect(try f.mutator.create(parent: "D", title: "First").createdID == "D1")
        #expect(f.exists("items/D/D1.md"))
        #expect(try f.mutator.create(parent: "D1", title: "Story").createdID == "D1.1")
    }

    @Test func aNewItemGoesLast() throws {
        let f = try Fixture()
        try f.mutator.create(parent: "R1", title: "Last")
        #expect(f.store.children(of: "R1").last?.title == "Last")
        #expect(f.store.children(of: "R1").last?.rank == 40)
    }

    @Test func aMentionedNumberIsNotReused() throws {
        // R9.3 is only a mention; the segment R9 has no item, but R9 is used and so is R9.3.
        let f = try Fixture()
        #expect(try f.mutator.create(parent: "R", title: "Seg").createdID == "R10")
        try f.mutator.create(parent: "R", title: "Next")
        #expect(f.store.item("R11") != nil)
    }

    @Test func aRetiredNumberIsNotReusedAndADeeperIDCountsForItsPrefix() throws {
        let f = try Fixture(retired: "R1.7: a.md\nR1.9.4: b.md\nR1.21b: c.md\nS4: d.md\n")
        #expect(try f.mutator.create(parent: "R1", title: "New").createdID == "R1.22")
        #expect(try f.mutator.create(parent: "S", title: "New").createdID == "S5")
    }

    // A held story comes back under its own ID, and the retired list lets go of it
    // in the same write.
    @Test func aRetiredIDComesBackUnderItself() throws {
        let f = try Fixture(retired: "R1.7: a.md\nR1.9.4: b.md\n")
        let set = try f.mutator.revive("R1.7", parent: "R1", title: "Back again", body: "The archived text.", size: "S")
        let item = try #require(f.store.item("R1.7"))
        #expect(item.title == "Back again" && item.body == "The archived text." && item.size == "S")
        #expect(item.parent == "R1" && item.status == .open && item.kind == .category)
        #expect(!f.store.retired.contains("R1.7") && f.store.retired.contains("R1.9.4"))
        let text = try String(contentsOf: f.dir.appendingPathComponent(RetiredIDs.fileName), encoding: .utf8)
        #expect(text == "R1.9.4: b.md\n")
        // one write: the item file and the list, and undo puts both back
        #expect(Set(set.changes.map(\.path)) == ["items/R/R1.7.md", RetiredIDs.fileName])
        try f.mutator.undo(set)
        #expect(f.store.item("R1.7") == nil && f.store.retired.contains("R1.7"))
        // and the allocator still never hands it out (R1.9.4 keeps R1.9 used, so the next is R1.10)
        #expect(try f.mutator.create(parent: "R1", title: "New").createdID == "R1.10")
    }

    @Test func onlyARetiredIDComesBack() throws {
        let f = try Fixture(retired: "R1.7: a.md\n")
        #expect(throws: MutationError.self) { try f.mutator.revive("R1.8", parent: "R1", title: "Never was") }
        #expect(throws: MutationError.self) { try f.mutator.revive("R1.1", parent: "R1", title: "Live") }
        #expect(throws: MutationError.self) { try f.mutator.revive("R1.7", parent: "R9", title: "No parent") }
        #expect(throws: MutationError.self) { try f.mutator.revive("R1.7", parent: "R1", title: "  ") }
        #expect(f.store.retired.contains("R1.7") && f.store.item("R1.7") == nil)
    }

    @Test func aGapIsNeverFilled() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] R1.1 A.\n- [ ] R1.5 B.\n")
        #expect(try f.mutator.create(parent: "R1", title: "New").createdID == "R1.6")
    }

    @Test func aDeletedNumberStaysUsedThroughAMention() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] R1.1 Names R1.40 and R12.2.\n")
        #expect(try f.mutator.create(parent: "R1", title: "New").createdID == "R1.41")
        #expect(try f.mutator.create(parent: "R", title: "New").createdID == "R13")
    }

    @Test func aPrefixOfAnotherNumberIsNotConfused() throws {
        let f = try Fixture("## R1 - One\n\n## R11 - Eleven\n\n- [ ] R11.9 A.\n")
        #expect(try f.mutator.create(parent: "R1", title: "New").createdID == "R1.1")
    }

    @Test func refusals() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] R1.1 A.\n- [ ] R1.1 B.\n")
        refused("no item") { try f.mutator.create(parent: "R9", title: "x") }
        refused("empty") { try f.mutator.create(parent: "R1", title: "  ") }
        refused("one line") { try f.mutator.create(parent: "R1", title: "a\nb") }
        refused("bad size") { try f.mutator.create(parent: "R1", title: "x", size: "huge") }
        refused("provisional") { try f.mutator.create(parent: "R1.1~L4", title: "x") }
    }

    @Test func aSecondWriterCannotTakeTheSameID() throws {
        let f = try Fixture()
        var other = try testMutator(dir: f.dir)
        try other.create(parent: "R1", title: "Theirs")
        #expect(throws: MutationError.changedOnDisk("items/R/R1.4.md")) {
            try f.mutator.create(parent: "R1", title: "Mine")
        }
        #expect(f.item("R1.4").title == "Theirs")
        // The refusal reloaded the store, so a retry gets the next number.
        #expect(try f.mutator.create(parent: "R1", title: "Mine").createdID == "R1.5")
    }
}

/// A store with one note, as the importer writes it.
private func noteFixture() throws -> Fixture {
    let f = try Fixture()
    let notes = f.dir.appendingPathComponent("notes")
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
    let text = "---\ntitle: Old title\nsource_commit: abc\nsource_sha256: def\nsource_lines: 3-4\n---\none two three four five\n"
    try Data(text.utf8).write(to: notes.appendingPathComponent("02-old-title.md"))
    f.mutator = try testMutator(dir: f.dir, today: { "2026-11-05" })
    return f
}

@Suite struct MutatorNoteTests {
    private let name = "02-old-title"

    private func note(_ f: Fixture) throws -> Note { try #require(f.store.notes.first { $0.name == name }) }
    private func file(_ f: Fixture) throws -> String {
        String(decoding: try Data(contentsOf: f.dir.appendingPathComponent("notes/\(name).md")), as: UTF8.self)
    }

    @Test func aRenameChangesTheTitleAndNothingElse() throws {
        let f = try noteFixture()
        try f.mutator.editNote(name, NoteEdit(title: " New title "))
        #expect(try file(f) == "---\ntitle: New title\nsource_commit: abc\nsource_sha256: def\nsource_lines: 3-4\n---\none two three four five\n")
    }

    @Test func anAdditionKeepsTheText() throws {
        let f = try noteFixture()
        try f.mutator.editNote(name, NoteEdit(bodyAddition: " More. "))
        #expect(try note(f).body == "one two three four five\n\nMore.\n")
    }

    @Test func aKeptBodyThatDropsMostOfTheWordsIsRefused() throws {
        let f = try noteFixture()
        refused("note 02") { try f.mutator.editNote(name, NoteEdit(body: "one six seven", keepsBody: true)) }
        #expect(try note(f).body == "one two three four five\n")
    }

    @Test func aPlainBodyReplaces() throws {
        let f = try noteFixture()
        try f.mutator.editNote(name, NoteEdit(body: "x\n"))
        #expect(try note(f).body == "x\n")
    }

    @Test func nothingChangedWritesNothing() throws {
        let f = try noteFixture()
        let set = try f.mutator.editNote(name, NoteEdit(title: "Old title"))
        #expect(set.isEmpty)
        #expect(ChangeLog.read(f.dir, id: name, since: nil, limit: 10).isEmpty)
    }

    @Test func theLogNamesTheNoteAndCarriesTheOldText() throws {
        let f = try noteFixture()
        try f.mutator.editNote(name, NoteEdit(title: "New title", body: "x\n"))
        let entry = try #require(ChangeLog.read(f.dir, id: name, since: nil, limit: 10).first)
        #expect(entry.op == "edit_note" && entry.ids == [name])
        let title = try #require(entry.changes.first { $0.field == "title" })
        #expect(title.before == .text("Old title") && title.after == .text("New title"))
        let body = try #require(entry.changes.first { $0.field == "body" })
        #expect(body.before == .text("one two three four five\n"))
    }

    @Test func aFileChangedSinceTheLoadIsNotOverwritten() throws {
        let f = try noteFixture()
        let edited = "---\ntitle: Old title\n---\nSomeone else's text.\n"
        try Data(edited.utf8).write(to: f.dir.appendingPathComponent("notes/\(name).md"))
        #expect(throws: MutationError.self) { try f.mutator.editNote(name, NoteEdit(title: "Mine")) }
        #expect(try file(f) == edited)
    }

    @Test func aRetiredNoteLeavesTheStoreAndKeepsItsBytes() throws {
        let f = try noteFixture()
        let bytes = try file(f)
        try f.mutator.retireNote(name)
        #expect(f.store.notes.isEmpty)
        let kept = f.dir.appendingPathComponent("notes/retired/\(name).md")
        #expect(String(decoding: try Data(contentsOf: kept), as: UTF8.self) == bytes)
        #expect(!FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("notes/\(name).md").path))
        #expect(try Store.load(f.dir).check().errors.isEmpty)
    }

    @Test func aRetireIsLoggedUnderTheStem() throws {
        let f = try noteFixture()
        try f.mutator.retireNote(name)
        let entry = try #require(ChangeLog.read(f.dir, id: name, since: nil, limit: 10).first)
        #expect(entry.op == "retire_note" && entry.ids == [name])
    }

    @Test func aNoteThatHoldsAnItemsTextIsNotRetired() throws {
        let f = try noteFixture()
        let path = f.dir.appendingPathComponent("items/R/R1.3.md")
        let text = String(decoding: try Data(contentsOf: path), as: UTF8.self)
        let held = text.replacingOccurrences(of: "reviewed: false\n", with: "reviewed: false\ndefined_in: \(name)\n")
        #expect(held != text)
        try Data(held.utf8).write(to: path)
        f.mutator = try testMutator(dir: f.dir, today: { "2026-11-05" })
        refused("R1.3") { try f.mutator.retireNote(name) }
        #expect(f.store.notes.count == 1)
    }

    @Test func aRetireDoesNotOverwriteAnEarlierOne() throws {
        let f = try noteFixture()
        let folder = f.dir.appendingPathComponent("notes/retired")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("earlier".utf8).write(to: folder.appendingPathComponent("\(name).md"))
        #expect(throws: (any Error).self) { try f.mutator.retireNote(name) }
        #expect(String(decoding: try Data(contentsOf: folder.appendingPathComponent("\(name).md")), as: UTF8.self) == "earlier")
        #expect(f.store.notes.count == 1)
    }

    @Test func aFileChangedSinceTheLoadIsNotRetired() throws {
        let f = try noteFixture()
        try Data("---\ntitle: Old title\n---\nNewer.\n".utf8).write(to: f.dir.appendingPathComponent("notes/\(name).md"))
        #expect(throws: MutationError.self) { try f.mutator.retireNote(name) }
    }

    @Test func refusals() throws {
        let f = try noteFixture()
        refused("no note") { try f.mutator.editNote("99-none", NoteEdit(title: "x")) }
        refused("empty") { try f.mutator.editNote(name, NoteEdit(title: " ")) }
        refused("body+= needs its text") { try f.mutator.editNote(name, NoteEdit(bodyAddition: " \n")) }
    }
}

private func entry(_ time: String, _ op: String, _ id: String = "R1.3", ttl: String? = nil) -> LogEntry {
    LogEntry(time: time, actor: "a", op: op, ids: [id],
             changes: ttl.map { [FieldChange(id: id, field: ClaimLease.ttlField, before: nil, after: .text($0))] } ?? [])
}

private let noon = ISO8601DateFormatter().date(from: "2026-11-06T12:00:00Z")!

@Suite struct ClaimLeaseTests {
    @Test func aTTLIsMinutesHoursOrDays() {
        #expect(ClaimLease.seconds("30m") == 1800)
        #expect(ClaimLease.seconds("4h") == 14400)
        #expect(ClaimLease.seconds("2d") == 172800)
        for bad in ["", "4", "h", "0h", "-1h", "1.5h", "4x", "4 h"] { #expect(ClaimLease.seconds(bad) == nil, "\(bad)") }
    }

    @Test func aClaimWithNoTTLHasTheDefault() throws {
        let lease = try #require(ClaimLease.read([entry("2026-11-06T07:00:00Z", "claim")])["R1.3"])
        #expect(lease.ttl == 4 * 3600)
        #expect(lease.overdue(at: noon) == 5 * 3600)
    }

    @Test func aClaimInsideItsTTLIsNotOverdue() throws {
        let lease = try #require(ClaimLease.read([entry("2026-11-06T09:00:00Z", "claim")])["R1.3"])
        #expect(lease.overdue(at: noon) == nil)
    }

    @Test func aRenewalRestartsTheClockAndKeepsTheTTL() throws {
        let log = [entry("2026-11-06T11:00:00Z", "renew"), entry("2026-11-05T00:00:00Z", "claim", ttl: "12h")]
        let lease = try #require(ClaimLease.read(log)["R1.3"])
        #expect(lease.renewed == "2026-11-06T11:00:00Z" && lease.ttl == 12 * 3600)
    }

    @Test func aRenewalCanChangeTheTTL() throws {
        let log = [entry("2026-11-06T02:00:00Z", "renew", ttl: "1h"), entry("2026-11-06T01:00:00Z", "claim", ttl: "12h")]
        #expect(try #require(ClaimLease.read(log)["R1.3"]).ttl == 3600)
    }

    @Test func aNewClaimStartsAgain() throws {
        let log = [entry("2026-11-06T03:00:00Z", "claim"), entry("2026-11-06T01:00:00Z", "claim", ttl: "12h")]
        #expect(try #require(ClaimLease.read(log)["R1.3"]).ttl == 4 * 3600)
    }

    @Test func theLogIsReadByTimeNotByPlace() throws {
        let log = [entry("2026-11-01T00:00:00Z", "claim"), entry("2026-11-06T11:00:00Z", "claim")]
        #expect(try #require(ClaimLease.read(log)["R1.3"]).renewed == "2026-11-06T11:00:00Z")
    }

    @Test func undoingAReleaseRestartsTheClock() throws {
        let log = [entry("2026-11-06T11:00:00Z", "undo release"), entry("2026-11-01T00:00:00Z", "claim")]
        #expect(try #require(ClaimLease.read(log)["R1.3"]).renewed == "2026-11-06T11:00:00Z")
    }

    @Test func otherEntriesAreNotARenewal() throws {
        let log = [entry("2026-11-06T11:00:00Z", "edit"), entry("2026-11-01T00:00:00Z", "claim")]
        #expect(try #require(ClaimLease.read(log)["R1.3"]).renewed == "2026-11-01T00:00:00Z")
    }

    @Test func noEntryMeansNoLease() {
        #expect(ClaimLease.read([])["R1.3"] == nil)
    }

    @Test func aBadTimeOrTTLInTheLogNeverStopsAnything() throws {
        #expect(try #require(ClaimLease.read([entry("yesterday", "claim")])["R1.3"]).overdue(at: noon) == nil)
        #expect(try #require(ClaimLease.read([entry("2026-11-06T01:00:00Z", "claim", ttl: "soon")])["R1.3"]).ttl == 4 * 3600)
    }

    @Test func overdueTimeReadsInHoursAndMinutes() {
        #expect(ClaimLease.words(5 * 3600 + 20 * 60) == "5h 20m")
        #expect(ClaimLease.words(40 * 60) == "40m")
        #expect(ClaimLease.words(3 * 86400 + 3600) == "73h 0m")
    }
}

@Suite struct MutatorLeaseTests {
    private func log(_ f: Fixture) -> [LogEntry] { ChangeLog.read(f.dir, id: "R1.3") }

    @Test func aClaimWithATTLLogsIt() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1", ttl: "12h")
        let change = try #require(log(f).first?.changes.first { $0.field == ClaimLease.ttlField })
        #expect(change.after == .text("12h") && change.id == "R1.3")
    }

    @Test func aClaimWithNoTTLLogsAsItDid() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(log(f).first?.changes.contains { $0.field == ClaimLease.ttlField } == false)
    }

    @Test func theHolderRenewsWithALogLineAndNoFileChange() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        let path = f.dir.appendingPathComponent("items/R/R1.3.md")
        let before = try Data(contentsOf: path)
        let set = try f.mutator.claim("R1.3", as: "lab-1", ttl: "1h")
        #expect(set.isEmpty && set.summary == "R1.3 renewed")
        #expect(try Data(contentsOf: path) == before)
        let line = try #require(log(f).first)
        #expect(line.op == "renew" && line.ids == ["R1.3"] && line.actor != "")
        #expect(line.changes.first?.after == .text("1h"))
    }

    @Test func aBadTTLWritesNothing() throws {
        let f = try Fixture()
        refused("bad ttl") { try f.mutator.claim("R1.3", as: "lab-1", ttl: "soon") }
        #expect(f.item("R1.3").claimedBy == nil)
    }

    @Test func anotherNameCannotRenew() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(throws: MutationError.self) { try f.mutator.claim("R1.3", as: "lab-2", ttl: "1h") }
        #expect(log(f).first?.op == "claim")
    }
}

@Suite struct MutatorEditTests {
    @Test func fieldsChangeAndOthersStay() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(title: " New title ", body: "New text\n", runsOn: ["a-box"], repos: ["x", "y"]))
        let item = f.item("R1.1")
        #expect(item.title == "New title")
        #expect(item.body == "New text\n")
        #expect(item.size == "M")
        #expect(item.runsOn == ["a-box"])
        #expect(item.repos == ["x", "y"])
    }

    @Test func aSizeCanBeSetAndCleared() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(size: "M-L"))
        #expect(f.item("R1.1").size == "M-L")
        try f.mutator.edit("R1.1", ItemEdit(size: .some(nil)))
        #expect(f.item("R1.1").size == nil)
    }

    @Test func aBodyGivenToAPackedChildClearsDefinedIn() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] **R1.1 A.** [ ] R1.1.1 Packed.\n")
        #expect(f.item("R1.1.1").definedIn == "R1.1")
        try f.mutator.edit("R1.1.1", ItemEdit(title: "Same place"))
        #expect(f.item("R1.1.1").definedIn == "R1.1")
        try f.mutator.edit("R1.1.1", ItemEdit(body: "Own text.\n"))
        #expect(f.item("R1.1.1").definedIn == nil)
    }

    @Test func anAdditionKeepsTheBodyAsAParagraphOfItsOwn() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: "Old text."))
        try f.mutator.edit("R1.1", ItemEdit(bodyAddition: "  One more.\nAnd a line.\n"))
        #expect(f.item("R1.1").body == "Old text.\n\nOne more.\nAnd a line.\n")
        try f.mutator.edit("R1.1", ItemEdit(bodyAddition: "Last."))
        #expect(f.item("R1.1").body == "Old text.\n\nOne more.\nAnd a line.\n\nLast.\n")
    }

    @Test func anAdditionToAnEmptyBodyIsTheBody() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: ""))
        try f.mutator.edit("R1.1", ItemEdit(bodyAddition: "First."))
        #expect(f.item("R1.1").body == "First.\n")
    }

    @Test func anAdditionNeedsItsText() throws {
        let f = try Fixture()
        refused("body+= needs its text") { try f.mutator.edit("R1.1", ItemEdit(bodyAddition: " \n ")) }
    }

    @Test func aKeptBodyThatDropsMostOfTheWordsIsRefusedAndNothingIsWritten() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: "one two three four five\n"))
        // Two of the five old words stay: under half.
        refused("keeps 40%") { try f.mutator.edit("R1.1", ItemEdit(body: "one two six seven eight nine", keepsBody: true)) }
        refused("keeps 0%") { try f.mutator.edit("R1.1", ItemEdit(body: "", keepsBody: true)) }
        // The same length is no defence: the words decide.
        refused("keeps 0%") { try f.mutator.edit("R1.1", ItemEdit(body: "six seven eight nine ten\n", keepsBody: true)) }
        #expect(f.item("R1.1").body == "one two three four five\n")
    }

    @Test func aRepeatedWordCountsOncePerUse() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: "same same same same other\n"))
        refused("keeps 20%") { try f.mutator.edit("R1.1", ItemEdit(body: "same\n", keepsBody: true)) }
    }

    @Test func aKeptBodyThatKeepsHalfTheWordsPasses() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: "one two three four\n"))
        try f.mutator.edit("R1.1", ItemEdit(body: "one two five six seven eight\n", keepsBody: true))
        #expect(f.item("R1.1").body == "one two five six seven eight\n")
    }

    @Test func aFirstBodyHasNothingToKeep() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: ""))
        try f.mutator.edit("R1.1", ItemEdit(body: "First text.\n", keepsBody: true))
        #expect(f.item("R1.1").body == "First text.\n")
    }

    @Test func aPlainBodyEditStillReplaces() throws {
        let f = try Fixture()
        try f.mutator.edit("R1.1", ItemEdit(body: "one two three four five\n"))
        try f.mutator.edit("R1.1", ItemEdit(body: "x\n"))
        #expect(f.item("R1.1").body == "x\n")
    }

    @Test func aPackedChildKeepsItsHolderUnlessItsBodyIsReplaced() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] **R1.1 A.** [ ] R1.1.1 Packed.\n")
        refused("R1.1") { try f.mutator.edit("R1.1.1", ItemEdit(bodyAddition: "More.")) }
        refused("R1.1") { try f.mutator.edit("R1.1.1", ItemEdit(body: "Own.\n", keepsBody: true)) }
        #expect(f.item("R1.1.1").definedIn == "R1.1")
        try f.mutator.edit("R1.1.1", ItemEdit(body: "Own.\n"))
        #expect(f.item("R1.1.1").definedIn == nil)
    }

    @Test func refusals() throws {
        let f = try Fixture()
        refused("empty") { try f.mutator.edit("R1.1", ItemEdit(title: "")) }
        refused("bad size") { try f.mutator.edit("R1.1", ItemEdit(size: "XXL")) }
        refused("runs_on") { try f.mutator.edit("R1.1", ItemEdit(runsOn: ["two words"])) }
        refused("repos") { try f.mutator.edit("R1.1", ItemEdit(repos: ["a,b"])) }
        refused("project") { try f.mutator.edit("R", ItemEdit(title: "x")) }
    }

    @Test func reviewedToggles() throws {
        let f = try Fixture()
        try f.mutator.setReviewed("R1.1", true)
        #expect(f.item("R1.1").reviewed)
        try f.mutator.setReviewed("R1.1", false)
        #expect(!f.item("R1.1").reviewed)
    }
}

@Suite struct MutatorLinkTests {
    @Test func linksAreStoredAndBlocksIsTheReverse() throws {
        let f = try Fixture()
        try f.mutator.link("R1.1", .blockedBy, "R1.2")
        try f.mutator.link("R1.3", .blockedBy, "R1.2")
        try f.mutator.link("R1.1", .sameAs, "R2.1")
        try f.mutator.link("R1.1", .related, "S1.1")
        #expect(f.item("R1.1").blockedBy == ["R1.2"])
        #expect(f.item("R1.1").sameAs == ["R2.1"])
        #expect(f.item("R1.1").related == ["S1.1"])
        #expect(f.store.blocks("R1.2") == ["R1.1", "R1.3"])
        #expect(f.item("R1.2").blockedBy.isEmpty)
        try f.mutator.unlink("R1.1", .blockedBy, "R1.2")
        #expect(f.store.blocks("R1.2") == ["R1.3"])
    }

    @Test func aBlockIsLiftedWhenTheTargetCloses() throws {
        let f = try Fixture()
        try f.mutator.link("R1.3", .blockedBy, "R1.2")
        #expect(f.store.readiness(of: "R1.3")?.state == .blocked)
        try f.mutator.setStatus("R1.2", .done)
        #expect(f.store.readiness(of: "R1.3")?.state == .ready)
        try f.mutator.setStatus("R1.2", .partial, note: "half")
        #expect(f.store.readiness(of: "R1.3")?.state == .blocked)
    }

    @Test func aRetiredTargetIsAllowedAndDoesNotBlock() throws {
        let f = try Fixture(retired: "R7.7: a.md\n")
        try f.mutator.link("R1.3", .blockedBy, "R7.7")
        #expect(f.store.readiness(of: "R1.3")?.state == .ready)
        #expect(f.store.check().errors.isEmpty)
    }

    @Test func aRepeatedLinkChangesNothing() throws {
        let f = try Fixture()
        try f.mutator.link("R1.1", .related, "R1.2")
        #expect(try f.mutator.link("R1.1", .related, "R1.2").isEmpty)
    }

    @Test func refusals() throws {
        let f = try Fixture()
        refused("no item") { try f.mutator.link("R1.1", .related, "R8.8") }
        refused("itself") { try f.mutator.link("R1.1", .related, "R1.1") }
        refused("has no") { try f.mutator.unlink("R1.1", .related, "R1.2") }
    }

    @Test func aBlockedByCycleIsRefusedDirectAndThroughOthers() throws {
        let f = try Fixture()
        try f.mutator.link("R1.1", .blockedBy, "R1.2")
        try f.mutator.link("R1.2", .blockedBy, "R1.3")
        refused("already blocked") { try f.mutator.link("R1.2", .blockedBy, "R1.1") }
        refused("already blocked") { try f.mutator.link("R1.3", .blockedBy, "R1.1") }
        // A cycle in another link type means nothing.
        try f.mutator.link("R1.3", .related, "R1.1")
    }
}

@Suite struct MutatorGuardTests {
    @Test func aChangedFileIsNeverOverwritten() throws {
        let f = try Fixture()
        try f.touch("R1.1")
        let elsewhere = try f.snapshot()
        #expect(throws: MutationError.changedOnDisk("items/R/R1.1.md")) { try f.mutator.setStatus("R1.1", .done) }
        #expect(try f.snapshot() == elsewhere)
        // The refusal reloaded, so the same edit now works on the newer file and keeps its text.
        try f.mutator.setStatus("R1.1", .done)
        #expect(f.item("R1.1").body.contains("edited elsewhere"))
    }

    @Test func aFileDeletedElsewhereIsAlsoStale() throws {
        let f = try Fixture()
        try FileManager.default.removeItem(at: f.dir.appendingPathComponent("items/R/R1.1.md"))
        #expect(throws: MutationError.changedOnDisk("items/R/R1.1.md")) { try f.mutator.setStatus("R1.1", .done) }
        #expect(f.store.item("R1.1") == nil)
    }

    @Test func oneStaleFileStopsAMultiFileChangeBeforeAnyWrite() throws {
        let f = try Fixture()
        try f.touch("R1.1.2")
        let before = try f.snapshot()
        #expect(throws: MutationError.self) { try f.mutator.move("R1.1", parent: "S1") }
        #expect(try f.snapshot() == before)
    }

    @Test func aReadOnlyStoreRefusesEveryWrite() throws {
        let f = try Fixture()
        try Data().write(to: f.dir.appendingPathComponent(StoreMarker.readOnly))
        let before = try f.snapshot()
        refused("read-only") { try f.mutator.setStatus("R1.1", .done) }
        refused("read-only") { try f.mutator.create(parent: "R1", title: "x") }
        #expect(try f.snapshot() == before)
    }

    @Test func anImportIsReadOnlyAndAStoreWithNeitherMarkerIsWritable() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try importing("## R1 - One\n\n- [ ] R1.1 A.\n").write(to: dir)
        var mutator = try testMutator(dir: dir)
        #expect(mutator.store.isReadOnly)
        refused("read-only") { try mutator.setReviewed("R1.1", true) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent(StoreMarker.readOnly))
        try mutator.reload()
        #expect(!mutator.store.isReadOnly)
        #expect(!mutator.store.isTrial)
        try mutator.setReviewed("R1.1", true)
    }

    @Test func withoutExclusiveRenameANewFileIsStillExclusiveAndWhole() throws {
        let f = try Fixture()
        f.mutator.exclusiveRename = { _, _ in ENOTSUP }
        let set = try f.mutator.create(parent: "R1", title: "Written in place")
        #expect(set.createdID == "R1.4")
        #expect(f.item("R1.4").title == "Written in place")
        #expect(try f.mutator.check(undoing: set))
    }

    /// Another writer takes the name after the stale check has passed, the only moment the
    /// exclusive step matters. Both ways of creating the file must refuse and keep theirs.
    @Test(arguments: [true, false])
    func aWriterLandingBetweenCheckAndSwapKeepsTheirFile(hasExclusiveRename: Bool) throws {
        let f = try Fixture()
        let target = f.dir.appendingPathComponent("items/R/R1.4.md")
        let exclusiveRename = f.mutator.exclusiveRename
        f.mutator.exclusiveRename = { from, to in
            FileManager.default.createFile(atPath: target.path, contents: Data("theirs".utf8))
            guard hasExclusiveRename else { return ENOTSUP }
            return exclusiveRename(from, to)
        }
        #expect(throws: MutationError.changedOnDisk("items/R/R1.4.md")) { try f.mutator.create(parent: "R1", title: "Mine") }
        #expect(try Data(contentsOf: target) == Data("theirs".utf8))
    }

    @Test func anExclusiveRenameCollisionIsChangedOnDisk() throws {
        let f = try Fixture()
        f.mutator.exclusiveRename = { _, _ in EEXIST }
        #expect(throws: MutationError.changedOnDisk("items/R/R1.4.md")) { try f.mutator.create(parent: "R1", title: "x") }
        #expect(!f.exists("items/R/R1.4.md"))
    }

    @Test func anyOtherRenameErrorIsARefusalAndLeavesNoFile() throws {
        let f = try Fixture()
        f.mutator.exclusiveRename = { _, _ in EACCES }
        refused("cannot create") { try f.mutator.create(parent: "R1", title: "x") }
        #expect(!f.exists("items/R/R1.4.md"))
        let names = try FileManager.default.contentsOfDirectory(atPath: f.dir.appendingPathComponent("items/R").path)
        #expect(!names.contains { $0.hasSuffix(".tmp") })
    }

    @Test func aFailedFileInAMoveRestoresTheOnesAlreadyMoved() throws {
        let f = try Fixture()
        let before = try f.snapshot()
        var calls = 0
        let exclusiveRename = f.mutator.exclusiveRename
        f.mutator.exclusiveRename = { from, to in
            calls += 1
            return calls == 2 ? EACCES : exclusiveRename(from, to)
        }
        refused("cannot create") { try f.mutator.move("R1.1", parent: "S1") }
        #expect(try f.snapshot() == before)
    }

    @Test func noTempFilesAreLeft() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.1", .done)
        try f.mutator.create(parent: "R1", title: "x")
        let names = try FileManager.default.contentsOfDirectory(atPath: f.dir.appendingPathComponent("items/R").path)
        #expect(!names.contains { $0.hasSuffix(".tmp") })
    }
}

@Suite struct UndoTests {
    /// Runs one operation, then undo, redo and undo again, checking the files each time.
    private func roundTrip(_ f: Fixture, _ operation: (inout Mutator) throws -> ChangeSet) throws {
        let before = try f.snapshot()
        var history = EditHistory()
        history.record(try operation(&f.mutator))
        let after = try f.snapshot()
        #expect(after != before)
        try history.undo(with: &f.mutator)
        #expect(try f.snapshot() == before)
        try history.redo(with: &f.mutator)
        #expect(try f.snapshot() == after)
        try history.undo(with: &f.mutator)
        #expect(try f.snapshot() == before)
    }

    @Test func everyOperationUndoesAndRedoes() throws {
        let plan = Fixture.plan
        try roundTrip(Fixture(plan)) { try $0.setStatus("R1.1", .done) }
        try roundTrip(Fixture(plan)) { try $0.reorder("R1.3", .before("R1.1")) }
        try roundTrip(Fixture(plan)) { try $0.move("R1.2", parent: "R2") }
        try roundTrip(Fixture(plan)) { try $0.move("R1.1", parent: "S1") }
        try roundTrip(Fixture(plan)) { try $0.create(parent: "R1", title: "New") }
        try roundTrip(Fixture(plan)) { try $0.edit("R1.1", ItemEdit(title: "x", body: "y\n")) }
        try roundTrip(Fixture(plan)) { try $0.link("R1.1", .blockedBy, "R1.2") }
        try roundTrip(Fixture(plan)) { try $0.setReviewed("R1.1", true) }
        let f = try Fixture(plan)
        try f.mutator.link("R1.1", .related, "R1.2")
        try roundTrip(f) { try $0.unlink("R1.1", .related, "R1.2") }
    }

    @Test func aRenumberUndoesAcrossItsFiles() throws {
        let f = try Fixture()
        try f.mutator.reorder("R1.3", .after("R1.1"))
        try f.mutator.reorder("R1.2", .after("R1.1"))
        try f.mutator.reorder("R1.3", .after("R1.1"))
        try roundTrip(f) { try $0.reorder("R1.2", .after("R1.1")) }
    }

    @Test func undoGoesThroughTheStaleWriteGuardAndStaysOnTheStack() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.setStatus("R1.1", .done))
        try f.touch("R1.1")
        let elsewhere = try f.snapshot()
        #expect(throws: MutationError.changedOnDisk("items/R/R1.1.md")) { try history.undo(with: &f.mutator) }
        #expect(try f.snapshot() == elsewhere)
        #expect(history.canUndo)
        #expect(!history.canRedo)
    }

    @Test func undoOfACreateRefusesWhenTheFileChanged() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.create(parent: "R1", title: "New"))
        try f.touch("R1.4")
        #expect(throws: MutationError.self) { try history.undo(with: &f.mutator) }
        #expect(f.exists("items/R/R1.4.md"))
    }

    @Test func aNewEditClearsRedoAndAnEmptyChangeIsNotRecorded() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.setStatus("R1.1", .done))
        try history.undo(with: &f.mutator)
        #expect(history.canRedo)
        history.record(try f.mutator.setReviewed("R1.2", true))
        #expect(!history.canRedo)
        history.record(try f.mutator.reorder("R1.2", .after("R1.1")))
        #expect(history.undoStack.count == 1)
    }
}

@Suite struct CheckGrowthTests {
    private let root = Item(id: "R", title: "Website", kind: .project, project: "R", rank: 10)
    private let span = LineSpan(start: 1, end: 2)

    private func item(_ id: String, parent: String = "R", kind: ItemKind = .segment) -> Item {
        Item(id: id, title: id, kind: kind, project: "R", parent: parent, rank: 10)
    }

    @Test func danglingLinksAreErrorsUnlessRetired() {
        var a = item("R1")
        a.blockedBy = ["R8"]
        a.sameAs = ["R9"]
        a.related = ["R7"]
        let errors = Store(items: [root, a], retired: RetiredIDs(files: ["R7": ["a.md"]])).check().errors
        #expect(errors == ["R1: blocked_by R8 does not exist", "R1: same_as R9 does not exist"])
    }

    @Test func aBlockedByCycleIsAnError() {
        var a = item("R1")
        a.blockedBy = ["R2"]
        var b = item("R2")
        b.blockedBy = ["R1"]
        #expect(Store(items: [root, a, b]).check().errors == ["R1: blocked_by cycle", "R2: blocked_by cycle"])
    }

    @Test func kindUnderKindWarnsOnImportedAndFailsOnCreated() {
        var imported = item("R1.1", kind: .category)
        imported.sourceLines = span
        let warned = Store(items: [root, imported]).check()
        #expect(warned.errors.isEmpty)
        #expect(warned.warnings == ["R1.1: category under the project R"])
        #expect(Store(items: [root, item("R1.1", kind: .category)]).check().errors == ["R1.1: category under the project R"])
    }

    @Test func aMissingStatusNoteWarnsOnImportedAndFailsOnCreated() {
        var imported = item("R1")
        imported.status = .partial
        imported.sourceLines = span
        #expect(Store(items: [root, imported]).check().warnings == ["R1: status partial has no status_note"])
        var created = item("R1")
        created.status = .killed
        #expect(Store(items: [root, created]).check().errors == ["R1: status killed has no status_note"])
    }

    @Test func anIDInTheStoreAndTheRetiredListIsAnError() {
        let store = Store(items: [root, item("R1")], retired: RetiredIDs(files: ["R1": ["a.md"]]))
        #expect(store.check().errors == ["R1: in the store and in the retired list"])
    }

    @Test func mentionsSplitIntoArchivedAndUnknown() {
        var a = item("R1")
        a.mentions = ["R7", "R8"]
        let result = Store(items: [root, a], retired: RetiredIDs(files: ["R7": ["a.md"]])).check()
        #expect(result.archived == ["R7": 1])
        #expect(result.unresolved == ["R8": 1])
    }

    @Test func theRetiredFileRoundTrips() throws {
        let retired = RetiredIDs(files: ["R1.2": ["a.md", "b.md"], "H10": ["c.md"]])
        #expect(retired.rendered() == "H10: c.md\nR1.2: a.md, b.md\n")
        #expect(try RetiredIDs(parsing: retired.rendered()) == retired)
        #expect(throws: FrontMatterError.self) { try RetiredIDs(parsing: "no separator\n") }
    }
}

@Suite struct ClaimTests {
    @Test func aReadyItemIsClaimedWithANameAndADate() throws {
        let f = try Fixture()
        let set = try f.mutator.claim("R1.3", as: " lab-1 ")
        #expect(set.summary == "R1.3 claimed by lab-1")
        #expect(f.item("R1.3").claimedBy == "lab-1")
        #expect(f.item("R1.3").claimed == "2026-11-05")
        let readiness = f.store.readiness(of: "R1.3")
        #expect(readiness?.state == .inProgress)
        #expect(readiness?.reason == "claimed by lab-1 since 2026-11-05")
        #expect(readiness?.isReady == false)
    }

    @Test func aPartialItemThatIsReadyCanBeClaimed() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", .partial, note: "the rest")
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(f.store.readiness(of: "R1.3")?.state == .inProgress)
    }

    @Test func aClaimedItemLeavesTheReadyListAndShowsInClaims() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        let list = f.store.readyList()
        #expect(!(list.reviewed + list.notReviewed).contains { $0.id == "R1.3" })
        #expect(f.store.claims().map(\.id) == ["R1.3"])
        #expect(f.store.claims(project: "S").isEmpty)
    }

    @Test func whatIsNotReadyIsRefusedWithTheReason() throws {
        let f = try Fixture()
        func refusal(_ id: String) -> String? {
            do {
                try f.mutator.claim(id, as: "lab-1")
                return nil
            } catch {
                return "\(error)"
            }
        }
        #expect(refusal("R")?.contains("project") == true)
        #expect(refusal("R1.1")?.contains("has open work below it") == true)
        try f.mutator.setStatus("R1.2", .deferred, note: "later")
        #expect(refusal("R1.2") == "R1.2 cannot be claimed: closed: deferred")
        try f.mutator.setHold("R1.3", "no box")
        #expect(refusal("R1.3") == "R1.3 cannot be claimed: held: no box")
        try f.mutator.setHold("R1.3", nil)
        try f.mutator.setOwnerAction("R1.3", "Sign it")
        #expect(refusal("R1.3") == "R1.3 cannot be claimed: needs the owner: Sign it")
        try f.mutator.setOwnerAction("R1.3", nil)
        try f.mutator.link("R1.3", .blockedBy, "R2.1")
        #expect(refusal("R1.3") == "R1.3 cannot be claimed: blocked by R2.1, which is open")
        #expect(f.store.claims().isEmpty)
    }

    @Test func anEmptyNameIsRefused() throws {
        let f = try Fixture()
        #expect(throws: MutationError.self) { try f.mutator.claim("R1.3", as: "  ") }
    }

    @Test func anotherNameIsToldWhoHasItAndTheSameNameChangesNothing() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(try f.mutator.claim("R1.3", as: "lab-1").isEmpty)
        #expect(throws: MutationError.refused("R1.3 is already claimed by lab-1 since 2026-11-05")) {
            try f.mutator.claim("R1.3", as: "lab-2")
        }
    }

    @Test func theSecondOfTwoWritersIsToldWhoGotIt() throws {
        let f = try Fixture()
        var other = try testMutator(dir: f.dir, today: { "2026-11-05" })
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(throws: MutationError.refused("R1.3 is already claimed by lab-1 since 2026-11-05")) {
            try other.claim("R1.3", as: "lab-2")
        }
        #expect(other.store.item("R1.3")?.claimedBy == "lab-1")
    }

    @Test func aClaimIsNotInherited() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.1.1", .done)
        try f.mutator.claim("R1.1.2", as: "lab-1")
        #expect(f.store.readiness(of: "R1.1")?.state == .container)
        try f.mutator.setStatus("R1.1.2", .done)
        try f.mutator.claim("R1.1", as: "lab-1")
        let child = try f.mutator.create(parent: "R1.1", title: "New").createdID ?? ""
        #expect(f.store.readiness(of: child)?.state == .ready)
    }

    @Test func anyoneMayReleaseAndTheLogSaysWho() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        var owner = try testMutator(dir: f.dir, actor: "owner", today: { "2026-11-05" })
        try owner.release("R1.3")
        try f.mutator.reload()
        #expect(f.item("R1.3").claimedBy == nil)
        #expect(f.item("R1.3").claimed == nil)
        #expect(f.store.readiness(of: "R1.3")?.state == .ready)
        let entry = ChangeLog.read(f.dir).first
        #expect(entry?.op == "release")
        #expect(entry?.actor == "owner")
        #expect(try f.mutator.release("R1.3").isEmpty)
    }

    @Test(arguments: [ItemStatus.done, .declined, .deferred, .killed])
    func closingDropsTheClaimInTheSameOperation(status: ItemStatus) throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        try f.mutator.setStatus("R1.3", status, note: status.requiresNote ? "why" : nil)
        #expect(f.item("R1.3").claimedBy == nil)
        #expect(f.item("R1.3").claimed == nil)
        #expect(ChangeLog.read(f.dir).first?.changes.contains { $0.field == "claimed_by" } == true)
    }

    @Test func partialKeepsTheClaim() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        try f.mutator.setStatus("R1.3", .partial, note: "the rest")
        #expect(f.item("R1.3").claimedBy == "lab-1")
    }

    @Test func aHoldKeepsTheClaimAndCheckWarns() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        try f.mutator.setHold("R1.3", "no box")
        #expect(f.item("R1.3").claimedBy == "lab-1")
        #expect(f.store.readiness(of: "R1.3")?.state == .held)
        #expect(f.store.claims().map(\.id) == ["R1.3"])
        #expect(f.store.check().warnings.contains("R1.3: claimed by lab-1, but not workable: held: no box"))
        try f.mutator.setHold("R1.3", nil)
        try f.mutator.setOwnerDecision("R1.3", "Which?", options: [OwnerOption("A"), OwnerOption("B")])
        #expect(f.item("R1.3").claimedBy == "lab-1")
        #expect(f.store.check().warnings.contains("R1.3: claimed by lab-1, but not workable: needs the owner: Which?"))
    }

    @Test func checkWarnsAboutAnOldClaimOnlyPastFourteenDays() throws {
        let f = try Fixture()
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(!f.store.check(today: "2026-11-19").warnings.contains { $0.contains("days ago") })
        #expect(f.store.check(today: "2026-11-20").warnings.contains("R1.3: claimed by lab-1 15 days ago"))
    }

    @Test func halfAClaimIsAnError() {
        let item = Item(id: "R1", title: "t", kind: .segment, project: "R", parent: "R", rank: 10, claimedBy: "lab-1")
        let project = Item(id: "R", title: "r", kind: .project, project: "R", rank: 10)
        #expect(Store(items: [project, item]).check().errors.contains("R1: claimed_by and claimed go together"))
    }

    @Test func aClaimUndoesAndIsLogged() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.claim("R1.3", as: "lab-1"))
        try history.undo(with: &f.mutator)
        #expect(f.item("R1.3").claimedBy == nil)
        try history.redo(with: &f.mutator)
        #expect(f.item("R1.3").claimedBy == "lab-1")
        #expect(ChangeLog.read(f.dir).map(\.op) == ["redo claim", "undo claim", "claim"])
        #expect(ChangeLog.read(f.dir).last?.changes.map(\.field) == ["claimed", "claimed_by"])
    }
}

@Suite struct FormatTwoTests {
    private func marker(_ f: Fixture) -> String {
        String(decoding: FileManager.default.contents(atPath: f.dir.appendingPathComponent(StoreMarkerFile.fileName).path) ?? Data(), as: UTF8.self)
    }

    private func named(_ f: Fixture, format: Int = 1) throws {
        try StoreFolder.writeMarker(f.dir, name: "The plan")
        if format > 1 { try StoreFolder.raiseFormat(f.dir, to: format) }
    }

    @Test func ordinaryWritesLeaveTheMarkerAlone() throws {
        let f = try Fixture()
        try named(f)
        let before = marker(f)
        try f.mutator.setStatus("R1.3", .done)
        try f.mutator.setHold("R1.2", "why")
        try f.mutator.edit("R2.1", ItemEdit(title: "New"))
        try f.mutator.create(parent: "R2", title: "More")
        try f.mutator.link("S1.1", .related, "R2.1")
        #expect(marker(f) == before)
        #expect(before == "format: 1\nname: The plan\n")
    }

    @Test func theFirstClaimRaisesTheMarkerAndKeepsTheName() throws {
        let f = try Fixture()
        try named(f)
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(marker(f) == "format: 2\nname: The plan\n")
        try f.mutator.claim("R2.1", as: "lab-1")
        #expect(marker(f) == "format: 2\nname: The plan\n")
        #expect(try Store.load(f.dir).name == "The plan")
    }

    @Test func aFolderFromBeforeMarkersGetsOneOnTheFirstClaim() throws {
        let f = try Fixture()
        try? FileManager.default.removeItem(at: f.dir.appendingPathComponent(StoreMarkerFile.fileName))
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect(marker(f) == "format: 2\nname: \(f.dir.lastPathComponent)\n")
    }

    @Test func aRefusedClaimLeavesTheMarkerAlone() throws {
        let f = try Fixture()
        try named(f)
        try f.mutator.setHold("R1.3", "why")
        #expect(throws: MutationError.self) { try f.mutator.claim("R1.3", as: "lab-1") }
        #expect(throws: MutationError.self) { try f.mutator.claim("R1.1", as: "lab-1") }
        #expect(marker(f) == "format: 1\nname: The plan\n")
        try Data().write(to: f.dir.appendingPathComponent(StoreMarker.readOnly))
        #expect(throws: MutationError.self) { try f.mutator.claim("R2.1", as: "lab-1") }
        #expect(marker(f) == "format: 1\nname: The plan\n")
    }

    @Test func undoingAClaimDoesNotLowerTheMarkerUnderAnother() throws {
        let f = try Fixture()
        try named(f)
        var history = EditHistory()
        history.record(try f.mutator.claim("R1.3", as: "lab-1"))
        try f.mutator.claim("R2.1", as: "lab-1")
        try history.undo(with: &f.mutator)
        #expect(f.item("R2.1").claimedBy == "lab-1")
        #expect(marker(f) == "format: 2\nname: The plan\n")
    }

    @Test func aReaderCappedAtFormatOneRefusesAFormatTwoStore() throws {
        let f = try Fixture()
        try named(f)
        #expect(try StoreFolder.readMarker(f.dir, knownFormat: 1)?.format == 1)
        try f.mutator.claim("R1.3", as: "lab-1")
        #expect { try StoreFolder.readMarker(f.dir, knownFormat: 1) } throws: { "\($0)".contains("has format 2") && "\($0)".contains("Update Bocka") }
        #expect(try StoreFolder.readMarker(f.dir)?.format == 2)
    }

    @Test func aFormatOneStoreReadsWithNoMigration() throws {
        let f = try Fixture()
        try named(f)
        #expect(try Store.load(f.dir).items.count == f.store.items.count)
        #expect(marker(f) == "format: 1\nname: The plan\n")
    }
}

@Suite struct PartialLoadTests {
    /// One item this build cannot read, as a newer build's file would be.
    private func damaged() throws -> (Fixture, String) {
        let f = try Fixture()
        let url = f.dir.appendingPathComponent("items/R/R2.1.md")
        var text = try String(contentsOf: url, encoding: .utf8)
        text = text.replacingOccurrences(of: "---\nid:", with: "---\nfrom_the_future: yes\nid:")
        try Data(text.utf8).write(to: url)
        try f.mutator.reload()
        return (f, "read-only, a file did not load: items/R/R2.1.md: this build does not know the field from_the_future; update Bocka")
    }

    @Test func theItemIsGoneAndTheReasonNamesTheFileAndTheField() throws {
        let (f, reason) = try damaged()
        #expect(f.store.item("R2.1") == nil)
        #expect(f.store.readOnlyReason == reason)
    }

    @Test func everyOperationIsRefusedWithThatLineAndNothingIsWritten() throws {
        let (f, reason) = try damaged()
        let refused = MutationError.refused(reason)
        let before = f.store.fileHashes
        #expect(throws: refused) { try f.mutator.setStatus("R1.3", .done) }
        #expect(throws: refused) { try f.mutator.reorder("R1.3", .end) }
        #expect(throws: refused) { try f.mutator.move("R1.3", parent: "R2") }
        #expect(throws: refused) { try f.mutator.create(parent: "R2", title: "Would repeat R2.1") }
        #expect(throws: refused) { try f.mutator.createProject("Q", title: "New") }
        #expect(throws: refused) { try f.mutator.edit("R1.3", ItemEdit(title: "New")) }
        #expect(throws: refused) { try f.mutator.link("R1.3", .related, "R2.1") }
        #expect(throws: refused) { try f.mutator.unlink("R1.3", .related, "R2.1") }
        #expect(throws: refused) { try f.mutator.setReviewed("R1.3", true) }
        #expect(throws: refused) { try f.mutator.setHold("R1.3", "why") }
        #expect(throws: refused) { try f.mutator.setOwnerDecision("R1.3", "which?", options: [OwnerOption("A"), OwnerOption("B")]) }
        #expect(throws: refused) { try f.mutator.setOwnerAction("R1.3", "do it") }
        #expect(throws: refused) { try f.mutator.claim("R1.3", as: "lab-1") }
        #expect(throws: refused) { try f.mutator.release("R1.3") }
        try f.mutator.reload()
        #expect(f.store.fileHashes == before)
        #expect(ChangeLog.read(f.dir).isEmpty)
    }

    @Test func undoAndRedoAreRefusedToo() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.setHold("R1.3", "why"))
        let url = f.dir.appendingPathComponent("items/R/R2.1.md")
        try Data("not a plan file".utf8).write(to: url)
        try f.mutator.reload()
        #expect(throws: MutationError.self) { try history.undo(with: &f.mutator) }
        #expect(f.item("R1.3").hold == "why")
        #expect(history.canUndo)
    }

    @Test func aNoteThatDoesNotLoadCountsToo() throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(at: f.dir.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try Data("not a note".utf8).write(to: f.dir.appendingPathComponent("notes/99-broken.md"))
        try f.mutator.reload()
        #expect(f.store.readOnlyReason?.contains("notes/99-broken.md") == true)
        #expect(throws: MutationError.self) { try f.mutator.setHold("R1.3", "why") }
    }

    @Test func checkReportsItAsAnError() throws {
        let (f, _) = try damaged()
        #expect(f.store.check().errors.contains("items/R/R2.1.md: this build does not know the field from_the_future; update Bocka"))
    }

    @Test func fixingTheFileMakesTheStoreWritableAgain() throws {
        let (f, _) = try damaged()
        let url = f.dir.appendingPathComponent("items/R/R2.1.md")
        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "from_the_future: yes\n", with: "")
        try Data(text.utf8).write(to: url)
        try f.mutator.reload()
        #expect(f.store.readOnlyReason == nil)
        try f.mutator.setHold("R1.3", "why")
        #expect(f.item("R1.3").hold == "why")
    }
}

@Suite struct StatusNoteTests {
    @Test(arguments: [ItemStatus.partial, .declined, .deferred, .killed])
    func theNoteChangesOnTheSameStatusAndKeepsTheDate(status: ItemStatus) throws {
        var day = "2026-11-05"
        let f = try Fixture()
        f.mutator = try Mutator(dir: f.dir, today: { day })
        try f.mutator.setStatus("R1.3", status, note: "first")
        let closed = f.item("R1.3").closed
        day = "2026-11-20"
        let set = try f.mutator.setStatus("R1.3", status, note: "second")
        #expect(f.item("R1.3").statusNote == "second")
        #expect(f.item("R1.3").status == status)
        #expect(f.item("R1.3").closed == closed)
        #expect(ChangeLog.read(f.dir).first?.changes.map(\.field) == ["status_note"])
        try f.mutator.undo(set)
        #expect(f.item("R1.3").statusNote == "first")
    }

    @Test func theSameStatusAndNoteChangeNothing() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", .partial, note: "first")
        #expect(try f.mutator.setStatus("R1.3", .partial, note: "first").isEmpty)
        #expect(ChangeLog.read(f.dir).count == 1)
    }
}

@Suite struct ClosedDateTests {
    @Test(arguments: [ItemStatus.done, .declined, .deferred, .killed])
    func everyClosedStatusSetsTheDate(status: ItemStatus) throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", status, note: status.requiresNote ? "why" : nil)
        #expect(f.item("R1.3").closed == "2026-11-05")
        #expect(ChangeLog.read(f.dir).first?.changes.contains { $0.field == "closed" && $0.after == .text("2026-11-05") } == true)
    }

    @Test(arguments: [ItemStatus.open, .partial])
    func reopeningClearsTheDate(status: ItemStatus) throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", .killed, note: "why")
        try f.mutator.setStatus("R1.3", status, note: status.requiresNote ? "the rest" : nil)
        #expect(f.item("R1.3").closed == nil)
    }

    @Test func movingBetweenClosedStatusesKeepsTheFirstDate() throws {
        var day = "2026-11-05"
        let f = try Fixture()
        f.mutator = try testMutator(dir: f.dir, today: { day })
        try f.mutator.setStatus("R1.3", .deferred, note: "later")
        day = "2026-11-20"
        try f.mutator.setStatus("R1.3", .killed, note: "no")
        try f.mutator.setStatus("R1.3", .done)
        #expect(f.item("R1.3").closed == "2026-11-05")
    }

    @Test func aClosedItemWithNoDateIsNotGivenOne() throws {
        let f = try Fixture("## R1 - One\n\n- [x] **R1.1 Alpha**\n")
        #expect(f.item("R1.1").status == .done)
        #expect(f.item("R1.1").closed == nil)
        try f.mutator.setStatus("R1.1", .killed, note: "no")
        #expect(f.item("R1.1").closed == nil)
    }
}

@Suite struct WaitingFieldTests {
    private func logged(_ f: Fixture) -> [LogEntry] { ChangeLog.read(f.dir) }

    @Test func aHoldNeedsAReasonAndALineOfItsOwn() throws {
        let f = try Fixture()
        for empty in ["", "   ", "\n"] {
            #expect(throws: MutationError.self) { try f.mutator.setHold("R1.3", empty) }
        }
        #expect(throws: MutationError.self) { try f.mutator.setHold("R1.3", "two\nlines") }
        #expect(f.item("R1.3").hold == nil)
        #expect(logged(f).isEmpty)
    }

    @Test func aHoldIsSetTrimmedAndReleased() throws {
        let f = try Fixture()
        try f.mutator.setHold("R1.1", "  waiting for the box  ")
        #expect(f.item("R1.1").hold == "waiting for the box")
        #expect(f.store.readiness(of: "R1.1.2")?.reason == "held by R1.1: waiting for the box")
        try f.mutator.setHold("R1.1", nil)
        #expect(f.item("R1.1").hold == nil)
        #expect(f.store.readiness(of: "R1.1.2")?.state == .ready)
    }

    @Test func releasingWhatIsNotHeldChangesNothing() throws {
        let f = try Fixture()
        #expect(try f.mutator.setHold("R1.1", nil).isEmpty)
        #expect(logged(f).isEmpty)
    }

    @Test func theOwnerFieldsFollowTheSameRules() throws {
        let f = try Fixture()
        #expect(throws: MutationError.self) { try f.mutator.setOwnerDecision("R1.3", " ", options: [OwnerOption("A"), OwnerOption("B")]) }
        #expect(throws: MutationError.self) { try f.mutator.setOwnerAction("R1.3", "") }
        try f.mutator.setOwnerDecision("R1.3", "Which box?", options: [OwnerOption("A"), OwnerOption("B")])
        try f.mutator.setOwnerAction("R1.2", "Sign the build")
        #expect(f.item("R1.3").ownerDecision == "Which box?")
        #expect(f.item("R1.2").ownerAction == "Sign the build")
        #expect(f.store.readiness(of: "R1.3")?.state == .needsOwner)
        try f.mutator.setOwnerDecision("R1.3", nil)
        try f.mutator.setOwnerAction("R1.2", nil)
        #expect(f.store.readiness(of: "R1.3")?.state == .ready)
        #expect(f.store.readiness(of: "R1.2")?.state == .ready)
    }

    @Test func aProjectIsNotHeldThroughTheMutationLayer() throws {
        let f = try Fixture()
        #expect(throws: MutationError.self) { try f.mutator.setHold("R", "no") }
    }

    @Test func aHoldUndoesRedoesAndIsLogged() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.mutator.setHold("R1.3", "why"))
        try history.undo(with: &f.mutator)
        #expect(f.item("R1.3").hold == nil)
        try history.redo(with: &f.mutator)
        #expect(f.item("R1.3").hold == "why")
        #expect(logged(f).map(\.op) == ["redo set_hold", "undo set_hold", "set_hold"])
        #expect(logged(f).last?.changes == [FieldChange(id: "R1.3", field: "hold", before: nil, after: .text("why"))])
    }

    @Test func aHoldIsRefusedOnAFileChangedOnDisk() throws {
        let f = try Fixture()
        let url = f.dir.appendingPathComponent("items/R/R1.3.md")
        try Data((try String(contentsOf: url, encoding: .utf8) + "more\n").utf8).write(to: url)
        #expect(throws: MutationError.changedOnDisk("items/R/R1.3.md")) { try f.mutator.setHold("R1.3", "why") }
    }

    @Test func aReadOnlyStoreRefusesAHold() throws {
        let f = try Fixture()
        try Data().write(to: f.dir.appendingPathComponent(StoreMarker.readOnly))
        #expect(throws: MutationError.self) { try f.mutator.setHold("R1.3", "why") }
    }

    @Test func tickingReviewedLeavesAMarkerInForceUntilItIsCleared() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] **R1.1 Alpha** ⏸ held.\n")
        try f.mutator.setReviewed("R1.1", true)
        #expect(f.store.readiness(of: "R1.1")?.state == .held)
        var history = EditHistory()
        history.record(try f.mutator.edit("R1.1", ItemEdit(markers: [])))
        #expect(f.store.readiness(of: "R1.1")?.state == .ready)
        try history.undo(with: &f.mutator)
        #expect(f.store.readiness(of: "R1.1")?.state == .held)
        #expect(logged(f).first?.op == "undo edit")
    }

    @Test func markersAreClearedThroughEditAndUnknownOnesRefused() throws {
        let f = try Fixture("## R1 - One\n\n- [ ] **R1.1 Alpha** ⏸ held.\n")
        #expect(f.item("R1.1").markers == ["hold"])
        #expect(f.store.readiness(of: "R1.1")?.state == .held)
        #expect(throws: MutationError.self) { try f.mutator.edit("R1.1", ItemEdit(markers: ["later"])) }
        try f.mutator.edit("R1.1", ItemEdit(markers: []))
        #expect(f.item("R1.1").markers.isEmpty)
        #expect(f.store.readiness(of: "R1.1")?.state == .ready)
        #expect(logged(f).first?.changes.map(\.field) == ["markers"])
    }
}

@Suite struct SweepMutationGuardTests {
    @Test(arguments: ["R1", "R1.1.1", "S"])
    func impossibleBlockersAreRefused(_ target: String) throws {
        let f = try Fixture()
        refused { try f.mutator.link("R1.1", .blockedBy, target) }
        #expect(f.item("R1.1").blockedBy.isEmpty)
    }

    @Test(arguments: [ItemStatus.done, .declined, .deferred, .killed])
    func closedParentsMustBeReopenedBeforeAddingChildren(_ status: ItemStatus) throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", status, note: status.requiresNote ? "reason" : nil)
        refused("reopen it first") { try f.mutator.create(parent: "R1.3", title: "Child") }
        #expect(f.store.children(of: "R1.3").isEmpty)
    }
}

/// A sync client that forks the log leaves a copy beside the month file. The log is
/// append-only, so the copy's lines belong in the month file and nobody has to merge by hand.
@Suite struct LogConflictCopyTests {
    private let month = "2026-11.jsonl", copyName = "2026-11.jsonl 2.jsonl"

    private func url(_ f: Fixture, _ name: String) -> URL { f.dir.appendingPathComponent("log/\(name)") }

    /// The fork as a sync client made it: the copy holds a line the month file lost, and the month
    /// file went on without it.
    private func forked() throws -> Fixture {
        let f = try Fixture()
        try ChangeLog.append(entry("2026-11-05T10:00:00Z", "set_status", "R1.1"), to: f.dir)
        try ChangeLog.append(entry("2026-11-05T10:00:01Z", "set_status", "R1.2"), to: f.dir)
        let both = try Data(contentsOf: url(f, month))
        try both.write(to: url(f, copyName))
        try (Data(both.split(separator: 0x0A)[0]) + Data([0x0A])).write(to: url(f, month))
        try ChangeLog.append(entry("2026-11-05T10:00:02Z", "set_status", "R1.3"), to: f.dir)
        return f
    }

    private func change(_ f: Fixture) throws {
        var mutator = try testMutator(dir: f.dir, today: { "2026-11-05" }, now: { "2026-11-05T11:00:00Z" })
        try mutator.setStatus("R2.1", .done)
    }

    @Test func aLogCopyFoldsInAtTheNextChange() throws {
        let f = try forked()
        #expect(try Store.load(f.dir).conflictCopies == ["log/\(copyName)"])
        try change(f)
        #expect(!FileManager.default.fileExists(atPath: url(f, copyName).path))
        #expect(try Store.load(f.dir).conflictCopies.isEmpty)
        // latest first, the line that came back in its place by time, none of them twice
        #expect(ChangeLog.read(f.dir).map(\.ids) == [["R2.1"], ["R1.3"], ["R1.2"], ["R1.1"]])
    }

    @Test func aCopyCutInsideALineStaysForAPerson() throws {
        let f = try forked()
        let handle = try FileHandle(forWritingTo: url(f, copyName))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{\"actor\":\"cl".utf8))
        try handle.close()
        try change(f)
        #expect(FileManager.default.fileExists(atPath: url(f, copyName).path))
        #expect(try Store.load(f.dir).conflictCopies == ["log/\(copyName)"])
        #expect(ChangeLog.read(f.dir).map(\.ids) == [["R2.1"], ["R1.3"], ["R1.1"]])
    }

    @Test func aLineWrittenTwiceIsReadOnce() throws {
        let f = try Fixture()
        let line = entry("2026-11-05T10:00:00Z", "set_status", "R1.1")
        try ChangeLog.append(line, to: f.dir)
        try ChangeLog.append(line, to: f.dir)
        #expect(ChangeLog.read(f.dir).count == 1)
    }
}

/// The owner's priority queue, one optional field per item, in the owner's order.
@Suite struct PriorityQueueTests {
    private func queue(_ f: Fixture) -> [String] { f.store.priorityQueue().map(\.id) }
    private func marker(_ f: Fixture) -> String {
        String(decoding: FileManager.default.contents(atPath: f.dir.appendingPathComponent(StoreMarkerFile.fileName).path) ?? Data(), as: UTF8.self)
    }

    @Test func marksGoToTheEndAndThePlacesPutThemWhereAsked() throws {
        let f = try Fixture()
        try f.mutator.setPriority("R1.3", .end)
        try f.mutator.setPriority("R2.1", .end)
        try f.mutator.setPriority("S1.1", .first)
        #expect(queue(f) == ["S1.1", "R1.3", "R2.1"])
        let between = try f.mutator.setPriority("R1.2", .before("R2.1"))
        #expect(between.changes.count == 1, "a midpoint rewrites one item")
        #expect(queue(f) == ["S1.1", "R1.3", "R1.2", "R2.1"])
        try f.mutator.setPriority("R2.1", .after("S1.1"))
        #expect(queue(f) == ["S1.1", "R2.1", "R1.3", "R1.2"])
        #expect(f.store.queuePosition(of: "R1.3") == 3)
        #expect(f.store.queuePosition(of: "R1.1") == nil)
    }

    @Test func aMarkAgainKeepsItsPlaceAndOffTakesItOut() throws {
        let f = try Fixture()
        try f.mutator.setPriority("R1.3", .end)
        try f.mutator.setPriority("R2.1", .end)
        #expect(try f.mutator.setPriority("R1.3", .end).isEmpty)
        #expect(queue(f) == ["R1.3", "R2.1"])
        try f.mutator.setPriority("R1.3", nil)
        #expect(queue(f) == ["R2.1"])
        #expect(f.item("R1.3").priority == nil)
        #expect(try f.mutator.setPriority("R1.3", nil).isEmpty)
    }

    @Test func noGapRenumbersTheQueueInOrder() throws {
        let f = try Fixture()
        try f.mutator.setPriority("R1.3", .end)
        try f.mutator.setPriority("R2.1", .end)
        for id in ["R1.2", "S1.1", "R1.1.1", "R1.1.2", "R1.1"] { try f.mutator.setPriority(id, .before("R2.1")) }
        #expect(queue(f) == ["R1.3", "R1.2", "S1.1", "R1.1.1", "R1.1.2", "R1.1", "R2.1"])
        let places = f.store.priorityQueue().compactMap(\.priority)
        #expect(places == places.sorted() && Set(places).count == places.count)
    }

    @Test func closingTakesAnItemOutAndReopeningDoesNotPutItBack() throws {
        let f = try Fixture()
        try f.mutator.setPriority("R1.3", .end)
        try f.mutator.setStatus("R1.3", .done)
        #expect(f.item("R1.3").priority == nil)
        try f.mutator.setStatus("R1.3", .open)
        #expect(queue(f).isEmpty)
    }

    @Test func refusesAClosedItemAPlaceOutsideTheQueueAndItself() throws {
        let f = try Fixture()
        try f.mutator.setStatus("R1.3", .declined, note: "not needed")
        refused("closed") { try f.mutator.setPriority("R1.3", .end) }
        try f.mutator.setPriority("R2.1", .end)
        refused("not in the priority queue") { try f.mutator.setPriority("S1.1", .before("R1.2")) }
        refused("itself") { try f.mutator.setPriority("R2.1", .after("R2.1")) }
        #expect(queue(f) == ["R2.1"])
    }

    @Test func theFieldIsWrittenOnlyWhenQueuedAndRoundTrips() throws {
        let f = try Fixture()
        let path = f.store.path(of: f.item("R2.1"))
        let text = { String(decoding: FileManager.default.contents(atPath: f.dir.appendingPathComponent(path).path) ?? Data(), as: UTF8.self) }
        #expect(!text().contains("priority"))
        try f.mutator.setPriority("R2.1", .end)
        #expect(text().contains("\npriority: 10\n"))
        try f.mutator.reload()
        #expect(f.item("R2.1").priority == 10)
        try f.mutator.setPriority("R2.1", nil)
        #expect(!text().contains("priority"))
    }

    @Test func aFormatSevenStoreIsLeftAloneUntilTheFirstMark() throws {
        let f = try Fixture()
        try StoreFolder.writeMarker(f.dir, name: "The plan")
        try StoreFolder.raiseFormat(f.dir, to: StoreMarkerFile.wakeFormat)
        let before = try f.snapshot()
        try f.mutator.reload()
        try f.mutator.setStatus("R1.2", .done)
        #expect(marker(f) == "format: 7\nname: The plan\n")
        #expect(try f.snapshot().filter { !$0.key.contains("R1.2") } == before.filter { !$0.key.contains("R1.2") })
        try f.mutator.setPriority("R2.1", .end)
        #expect(marker(f) == "format: \(StoreMarkerFile.priorityFormat)\nname: The plan\n")
        #expect(StoreMarkerFile.priorityFormat == 8 && StoreMarkerFile.currentFormat == 8)
    }

    @Test func eachChangeIsALogLineWithItsActor() throws {
        let f = try Fixture()
        var owner = try testMutator(dir: f.dir, actor: Actor.app, today: { "2026-11-05" })
        try owner.setPriority("R2.1", .end)
        try f.mutator.reload()
        try f.mutator.setPriority("R1.3", .first)
        try f.mutator.setPriority("R2.1", nil)
        // newest first, as bocka changes lists them
        let rows = Changes.rows(ChangeLog.read(f.dir), all: true).filter { $0.changes.contains { $0.field == "priority" } }.reversed()
        #expect(rows.map(\.text) == ["put in the priority queue", "put in the priority queue", "taken out of the priority queue"])
        #expect(rows.map(\.actor) == [Actor.app, "cli", "cli"])
        #expect(rows.first?.byOwner == true)
        #expect(Changes.listed.contains("priority"))
    }

    @Test func undoAndRedoRestoreThePlace() throws {
        let f = try Fixture()
        try f.mutator.setPriority("R1.3", .end)
        let set = try f.mutator.setPriority("R2.1", .first)
        #expect(try f.mutator.check(undoing: set))
        #expect(queue(f) == ["R2.1", "R1.3"])
        try f.mutator.undo(set)
        #expect(queue(f) == ["R1.3"])
    }

    @Test func readyShowsTheQueueFirstReviewedOrNotAndOnlyWhatIsReady() throws {
        let f = try Fixture()
        try f.mutator.setReviewed("R1.2", true)
        try f.mutator.setReviewed("R2.1", true)
        try f.mutator.setHold("R1.3", "waiting")
        try f.mutator.setPriority("S1.1", .end)
        try f.mutator.setPriority("R1.3", .end)
        try f.mutator.setPriority("R2.1", .end)
        let list = f.store.readyList()
        #expect(list.priority.map(\.id) == ["S1.1", "R2.1"])
        #expect(list.reviewed.map(\.id) == ["R1.2"])
        #expect(!list.notReviewed.contains { $0.id == "S1.1" })
        #expect(list.pickOrder.map(\.id) == ["S1.1", "R2.1", "R1.2"])
        #expect(queue(f) == ["S1.1", "R1.3", "R2.1"], "a held item stays queued")
        let claimed = try f.mutator.claimReady(as: "worker")
        #expect(claimed?.summary.hasPrefix("S1.1") == true, "the first ready item of the queue goes first")
    }

    /// The queue is an order, not a lock. A mark changes order and display only.
    @Test func anUnmarkedReadyItemIsClaimableWhileTheQueueHoldsReadyItems() throws {
        let f = try Fixture()
        try f.mutator.setReviewed("R1.2", true)
        try f.mutator.setPriority("S1.1", .end)
        try f.mutator.setPriority("R2.1", .end)
        #expect(f.store.readyList().priority.count == 2)
        #expect(f.store.readiness(of: f.item("R1.2")).isReady)
        try f.mutator.claim("R1.2", as: "worker")
        #expect(f.item("R1.2").claimedBy == "worker")
        try f.mutator.setStatus("R1.3", .done)
        #expect(f.item("R1.3").status == .done, "an unmarked item closes as before")
        #expect(Set(Readiness.State.allCases.map(\.rawValue)) == ["closed", "under a closed item", "has open work below it", "held", "blocked", "needs the owner", "in progress", "ready"])
    }
}
