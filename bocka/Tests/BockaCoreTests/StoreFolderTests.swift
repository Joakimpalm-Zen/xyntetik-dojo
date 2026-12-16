import Foundation
import Testing
@testable import BockaCore

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
}

private func write(_ text: String, _ path: String, in dir: URL) throws {
    let url = dir.appendingPathComponent(path)
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url)
}

@Suite struct StoreMarkerTests {
    @Test func aNewStoreHasAMarkerAndNoProjects() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir, name: "The plan")
        let store = try Store.load(dir)
        #expect(store.name == "The plan")
        #expect(store.projects.isEmpty)
        #expect(!store.isReadOnly)
        #expect(!store.isTrial)
        #expect(try StoreFolder.readMarker(dir) == StoreMarkerFile(format: 1, name: "The plan"))
        #expect(store.check().errors.isEmpty)
    }

    @Test func theNameDefaultsToTheFolder() throws {
        let dir = scratch().appendingPathComponent("My plan")
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        try StoreFolder.create(at: dir)
        #expect(try Store.load(dir).name == "My plan")
    }

    @Test func aPlanIsRenamedAndKeepsItsFormat() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir, name: "First name")
        // A plan that has moved to a later format must not be set back by a rename.
        try Data("format: 2\nname: First name\n".utf8).write(to: dir.appendingPathComponent(StoreMarkerFile.fileName))
        let locks = dir.appendingPathComponent(".test-locks")
        try StoreFolder.setName(dir, to: "  Second name ", lockDirectory: locks)
        let marker = try StoreFolder.readMarker(dir)
        #expect(marker?.name == "Second name")
        #expect(marker?.format == 2)
        #expect(throws: StoreError.self) { try StoreFolder.setName(dir, to: "  ", lockDirectory: locks) }
        #expect(throws: StoreError.self) { try StoreFolder.setName(dir, to: "two\nlines", lockDirectory: locks) }
        #expect(try StoreFolder.readMarker(dir)?.name == "Second name")
    }

    @Test func aNewerFormatIsRefusedInPlainWords() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        try write("format: 99\nname: Later\n", StoreMarkerFile.fileName, in: dir)
        #expect { try Store.load(dir) } throws: { "\($0)".contains("format 99") && "\($0)".contains("Update Bocka") }
    }

    @Test func aBrokenMarkerIsRefused() throws {
        #expect(throws: (any Error).self) { try StoreMarkerFile(parsing: "format: 1\n") }
        #expect(throws: (any Error).self) { try StoreMarkerFile(parsing: "format: 1\nname: x\ncolour: red\n") }
    }

    @Test func aFolderFromBeforeMarkersStillOpens() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items"), withIntermediateDirectories: true)
        #expect(StoreFolder.isStore(dir))
        #expect(try Store.load(dir).name == dir.lastPathComponent)
    }

    @Test func aFolderThatIsNotAStoreIsRefused() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        #expect(!StoreFolder.isStore(dir))
        #expect(throws: StoreError.self) { try Store.load(dir) }
    }

    @Test func aNonEmptyFolderIsNeverTakenOverAndDSStoreDoesNotCount() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("mine", "thesis.docx", in: dir)
        #expect { try StoreFolder.create(at: dir) } throws: { "\($0)".contains("not empty") }
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("items").path))
        try FileManager.default.removeItem(at: dir.appendingPathComponent("thesis.docx"))
        try write("", ".DS_Store", in: dir)
        try StoreFolder.create(at: dir)
        #expect { try StoreFolder.create(at: dir) } throws: { "\($0)".contains("already a plan folder") }
    }

    @Test func aNameMustBeOneLine() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: StoreError.self) { try StoreFolder.create(at: dir, name: "a\nb") }
    }

    @Test func anImportWritesTheMarkerReadOnlyByDefaultAndWritableOnRequest() throws {
        let base = scratch()
        defer { try? FileManager.default.removeItem(at: base) }
        let plan = base.appendingPathComponent("plan.md")
        try write("# P\n\n## R1 - One\n\n- [ ] R1.1 A.\n", "plan.md", in: base)
        let record = base.appendingPathComponent("record")
        let first = try ImportOutcome.run(plan: plan, archive: nil, out: record, readOnly: true, requireEmpty: false)
        #expect(first.accounting.passed)
        #expect(try Store.load(record).isReadOnly)
        #expect(try StoreFolder.readMarker(record)?.name == "record")
        // Repeating an import replaces it, marker included.
        _ = try ImportOutcome.run(plan: plan, archive: nil, out: record, readOnly: true, requireEmpty: false)

        let live = base.appendingPathComponent("live")
        let outcome = try ImportOutcome.run(plan: plan, archive: nil, out: live, readOnly: false, requireEmpty: true, name: "Live")
        let store = try Store.load(live)
        #expect(!store.isReadOnly)
        #expect(!store.isTrial)
        #expect(store.name == "Live")
        #expect(store.projects.map(\.id) == ["R"])
        #expect(FileManager.default.fileExists(atPath: outcome.report.path))
        #expect(outcome.summary.contains { $0.contains("PASS") })
        var mutator = try testMutator(dir: live)
        try mutator.setReviewed("R1.1", true)
        // The destination of a writable import must be empty.
        #expect(throws: StoreError.self) { try ImportOutcome.run(plan: plan, archive: nil, out: live, readOnly: false, requireEmpty: true) }
    }
}

@Suite struct ProjectTests {
    private func store(_ plan: String = "## R1 - One\n\n- [ ] R1.1 Names R9.3 and K7.2.\n", retired: String = "Q4.1: a.md\n") throws -> (URL, Mutator) {
        let dir = scratch()
        try importing(plan).write(to: dir, readOnly: false)
        try write(retired, RetiredIDs.fileName, in: dir)
        return (dir, try testMutator(dir: dir))
    }

    @Test func aProjectIsAnItemAndGoesLast() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try mutator.createProject("AB", title: "Alpha Beta")
        #expect(set.createdID == "AB")
        #expect(mutator.store.projects.map(\.id) == ["R", "AB"])
        #expect(mutator.store.projects.last?.title == "Alpha Beta")
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/AB/AB.md").path))
        #expect(try mutator.create(parent: "AB", title: "First").createdID == "AB1")
        #expect(try mutator.create(parent: "AB1", title: "Story").createdID == "AB1.1")
        #expect(mutator.store.item("AB1.1")?.displayID(inLane: true) == "1.1")
        #expect(try Store.load(dir).check().errors.isEmpty)
    }

    @Test func theFirstProjectGoesIntoAnEmptyStore() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        var mutator = try testMutator(dir: dir)
        try mutator.createProject("X", title: "One")
        #expect(mutator.store.projects.map(\.rank) == [10])
    }

    @Test(arguments: ["", "ABCD", "ab", "A1", "A B", "Å"])
    func badLettersAreRefused(letters: String) throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: MutationError.self) { try mutator.createProject(letters, title: "x") }
    }

    @Test func takenLettersAreRefused() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: MutationError.refused("there is already a project R")) { try mutator.createProject("R", title: "x") }
        #expect(throws: MutationError.refused("Q is taken: the retired list has Q4.1")) { try mutator.createProject("Q", title: "x") }
        #expect(throws: MutationError.self) { try mutator.createProject("K", title: " ") }
    }

    @Test func undoRemovesTheProject() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let set = try mutator.createProject("AB", title: "x")
        try mutator.undo(set)
        #expect(mutator.store.item("AB") == nil)
    }
}

@Suite struct ConflictCopyTests {
    private func imported() throws -> URL {
        let dir = scratch()
        try importing("## R1 - One\n\n- [ ] **R1.1 A**\n- [ ] R1.2 B.\n\n# Note\n\nText.\n").write(to: dir, readOnly: false)
        return dir
    }

    @Test func sharedShapesAreSkippedAndWarnedAbout() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        let names = [
            "items/R/R1.1 (conflict).md", "items/R/R1.1-DESKTOP-ABC.md", "items/R/R1.1 2.md",
            "items/R/R1.1 (Someone's conflicted copy 2026-11-05).md", "items/R/R1.1.conflict", "notes/01-note-DESKTOP-ABC.md",
            "log/2026-11-DESKTOP-ABC.jsonl", "bocka-store-DESKTOP-ABC", "retired-ids-DESKTOP-ABC.txt", "items/R 2/R1.1.md",
        ]
        for name in names { try write("---\nid: R1.1\n---\n", name, in: dir) }
        let store = try Store.load(dir)
        #expect(store.items.filter { $0.id == "R1.1" }.count == 1)
        #expect(store.loadErrors.isEmpty)
        #expect(Set(store.conflictCopies) == Set(names.map { $0 == "items/R 2/R1.1.md" ? "items/R 2" : $0 }))
        let result = store.check()
        #expect(result.errors.isEmpty)
        #expect(result.warnings.filter { $0.hasPrefix("conflict copy: ") }.count == names.count)
        #expect(result.warnings.contains { $0.contains("items/R/R1.1-DESKTOP-ABC.md") })
    }

    @Test func theLoaderIgnoresDotFilesAndNoteDSStore() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("", "items/R/.DS_Store", in: dir)
        try write("", ".DS_Store", in: dir)
        try write("x", "items/R/.hidden.md", in: dir)
        try write("", "items/.DS_Store", in: dir)
        let store = try Store.load(dir)
        #expect(store.conflictCopies.isEmpty)
        #expect(store.loadErrors.isEmpty)
    }

    @Test func aLeftoverTempFileIsIgnoredAndReported() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("half", "items/R/.ABC.tmp", in: dir)
        let store = try Store.load(dir)
        #expect(store.leftoverTemp == ["items/R/.ABC.tmp"])
        #expect(store.check().warnings == ["leftover temp file: items/R/.ABC.tmp, under a minute old (not a name Bocka gives its temp files, so it is left alone)"])
    }

    /// An interrupted write leaves its temp file, named by Bocka with a dot, a UUID and .tmp. The
    /// warning says how old it is, and a check removes it once it is a day old: that one, and nothing
    /// that is younger or only looks like it.
    @Test func anOldTempFileOfBockasOwnNamingIsRemovedAndNothingElse() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try importing("## R1 - One\n\n- [ ] R1.1 A.\n").write(to: dir, readOnly: false)
        let now = Date()
        func leave(_ path: String, hoursAgo: Double) throws {
            try write("half", path, in: dir)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-hoursAgo * 3600)],
                                                  ofItemAtPath: dir.appendingPathComponent(path).path)
        }
        let old = "items/R/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp"
        let young = "items/R/.11111111-2222-4333-8444-555555555555.tmp"
        let similar = ["items/R/.ABC.tmp", "items/R/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp.bak.tmp", "notes/.not-a-uuid-but-36-characters-long-xx.tmp"]
        // Half an hour past each whole count: a file's time is kept less finely than a Date, and an age of
        // exactly five days can read as a hair under.
        try leave(old, hoursAgo: 5 * 24 + 0.5)
        try leave(young, hoursAgo: 23.5)
        for path in similar { try leave(path, hoursAgo: 30 * 24 + 0.5) }
        try leave("notes/.0F0F0F0F-0F0F-4F0F-8F0F-0F0F0F0F0F0F.tmp", hoursAgo: 25)

        var store = try Store.load(dir)
        #expect(store.leftoverTemp.count == 6)
        let before = store.check(now: now).warnings.filter { $0.hasPrefix("leftover temp file") }
        #expect(before.contains("leftover temp file: \(old), 5 days old (an interrupted write left it; bocka check removes it once it is a day old)"))
        #expect(before.contains("leftover temp file: \(young), 23 hours old (an interrupted write left it; bocka check removes it once it is a day old)"))
        #expect(before.contains("leftover temp file: items/R/.ABC.tmp, 30 days old (not a name Bocka gives its temp files, so it is left alone)"))

        let removed = store.removeOldTemp(in: dir, now: now)
        #expect(removed.map(\.path).sorted() == [old, "notes/.0F0F0F0F-0F0F-4F0F-8F0F-0F0F0F0F0F0F.tmp"].sorted())
        #expect(removed.first { $0.path == old }.map { Store.ageWords($0.age) } == "5 days")
        func there(_ path: String) -> Bool { FileManager.default.fileExists(atPath: dir.appendingPathComponent(path).path) }
        #expect(!there(old))
        #expect(there(young))
        #expect(similar.allSatisfy(there))
        // the plan itself is untouched, and what stays is still said
        #expect(there("items/R/R1.1.md"))
        let after = try Store.load(dir)
        #expect(after.leftoverTemp.sorted() == ([young] + similar).sorted())
        #expect(store.check(now: now).warnings.filter { $0.hasPrefix("leftover temp file") }.count == 4)
        #expect(after.check().errors.isEmpty)
    }

    @Test func aPlanThatRefusesWritesKeepsItsLeftovers() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try importing("## R1 - One\n\n- [ ] R1.1 A.\n").write(to: dir)   // read-only, as an import is
        let old = "items/R/.38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp"
        try write("half", old, in: dir)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-10 * 86400)], ofItemAtPath: dir.appendingPathComponent(old).path)
        var store = try Store.load(dir)
        #expect(store.isReadOnly)
        #expect(store.removeOldTemp(in: dir).isEmpty)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent(old).path))
    }

    @Test func agesAreSaidInTheLargestWholeUnit() {
        #expect(Store.ageWords(0) == "under a minute" && Store.ageWords(59) == "under a minute")
        #expect(Store.ageWords(60) == "1 minute" && Store.ageWords(3599) == "59 minutes")
        #expect(Store.ageWords(3600) == "1 hour" && Store.ageWords(86399) == "23 hours")
        #expect(Store.ageWords(86400) == "1 day" && Store.ageWords(5 * 86400 + 5) == "5 days")
        #expect(Store.isOwnTempName(".38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp"))
        #expect(!Store.isOwnTempName("38ADC8CA-48BB-4274-9C44-2157C84F6DFB.tmp") && !Store.isOwnTempName(".38ADC8CA-48BB-4274-9C44-2157C84F6DFB.md"))
    }

    @Test func aFileThatSaysItIsAnotherItemIsACopyByContent() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        let real = try Data(contentsOf: dir.appendingPathComponent("items/R/R1.1.md"))
        try real.write(to: dir.appendingPathComponent("items/R/R1.77.md"))
        let store = try Store.load(dir)
        #expect(store.conflictCopies == ["items/R/R1.77.md"])
        #expect(store.items.filter { $0.id == "R1.1" }.count == 1)
        #expect(store.fileHashes["items/R/R1.77.md"] == nil)
        let check = store.check()
        #expect(check.errors.isEmpty)
        #expect(check.warnings.contains { $0.hasPrefix("conflict copy: items/R/R1.77.md") })
    }

    @Test func aMismatchWithNoRealFileStaysTheGenericError() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("items/R/R1.1.md")
        try FileManager.default.moveItem(at: url, to: dir.appendingPathComponent("items/R/R1.77.md"))
        let store = try Store.load(dir)
        #expect(store.conflictCopies.isEmpty)
        #expect(store.check().errors.contains("items/R/R1.77.md: the id is R1.1"))
    }

    @Test func aCopyDoesNotStopAnEdit() throws {
        let dir = try imported()
        defer { try? FileManager.default.removeItem(at: dir) }
        try write("---\nid: R1.1\n---\n", "items/R/R1.1-DESKTOP-ABC.md", in: dir)
        var mutator = try testMutator(dir: dir)
        try mutator.setStatus("R1.1", .done)
        #expect(mutator.store.conflictCopies.count == 1)
    }
}

@Suite struct ConfigTests {
    private let nothing: [String: String] = [:]

    @Test func theOrderIsFlagThenEnvironmentThenConfig() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = BockaConfig(dir: dir)
        #expect(StoreLocation.resolve(flag: nil, environment: nothing, config: config) == nil)
        try config.setStore(URL(fileURLWithPath: "/plans/a"))
        #expect(StoreLocation.resolve(flag: nil, environment: nothing, config: config)
            == StoreLocation(url: URL(fileURLWithPath: "/plans/a"), source: .config))
        #expect(StoreLocation.resolve(flag: nil, environment: ["BOCKA_STORE": "/e"], config: config)?.source == .environment)
        #expect(StoreLocation.resolve(flag: "/f", environment: ["BOCKA_STORE": "/e"], config: config)
            == StoreLocation(url: URL(fileURLWithPath: "/f"), source: .flag))
    }

    @Test func theConfigIsOneLineWithTheAbsolutePath() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try BockaConfig(dir: dir).setStore(URL(fileURLWithPath: "/plans/a b"))
        #expect(String(decoding: try Data(contentsOf: dir.appendingPathComponent("store")), as: UTF8.self) == "/plans/a b\n")
    }

    @Test func recentIsLatestFirstWithoutRepeatsAndCapped() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = BockaConfig(dir: dir)
        for n in 1...10 { try config.setStore(URL(fileURLWithPath: "/p/\(n)")) }
        try config.setStore(URL(fileURLWithPath: "/p/7"))
        #expect(config.recent.count == 8)
        #expect(config.recent.first?.path == "/p/7")
        #expect(config.recent.filter { $0.path == "/p/7" }.count == 1)
    }

    @Test func theEnvironmentMovesTheConfig() {
        #expect(BockaConfig.standard(environment: ["BOCKA_CONFIG_DIR": "/c"]).dir.path == "/c")
        #expect(BockaConfig.standard(environment: [:]).dir.path.hasSuffix(".config/bocka"))
    }

    @Test func aRenamedPaneIsAskedForItsNameAndTheOldOneIsTheFallback() {
        let inDojo = ["DOJO_PANE": "old"]
        #expect(Actor.resolve(flag: nil, environment: inDojo, pane: { "new" }) == "new")
        #expect(Actor.resolve(flag: nil, environment: inDojo, pane: { nil }) == "old")
        #expect(Actor.resolve(flag: nil, environment: inDojo, pane: { "" }) == "old")
    }

    @Test func aNameGivenOutrightWinsAndNothingIsAsked() {
        var asked = false
        let pane: () -> String? = { asked = true; return "new" }
        #expect(Actor.resolve(flag: "me", environment: ["DOJO_PANE": "old"], pane: pane) == "me")
        #expect(Actor.resolve(flag: nil, environment: ["BOCKA_ACTOR": "set", "DOJO_PANE": "old"], pane: pane) == "set")
        #expect(!asked)
    }

    @Test func outsideDojoNothingIsAsked() {
        var asked = false
        #expect(Actor.resolve(flag: nil, environment: [:], pane: { asked = true; return "new" }) == "cli")
        #expect(!asked)
    }

    @Test func theCallersPaneIsTheOneMarkedWithAStar() {
        let listing = """
          leader       claude local          running  queued=0 model-a
          other-one    codex  local          idle     queued=0 model-b
        * laptop       claude local          running  queued=0 model-a

        """
        #expect(Actor.markedPane(in: listing) == "laptop")
        #expect(Actor.markedPane(in: "  leader claude local\n") == nil)
        #expect(Actor.markedPane(in: "") == nil)
        #expect(Actor.markedPane(in: "* \n") == nil)
    }

    @Test func theActorIsFlagThenEnvironmentThenPaneThenCLI() {
        #expect(Actor.resolve(flag: "me", environment: ["BOCKA_ACTOR": "a", "DOJO_PANE": "p"]) == "me")
        #expect(Actor.resolve(flag: nil, environment: ["BOCKA_ACTOR": "a", "DOJO_PANE": "p"]) == "a")
        #expect(Actor.resolve(flag: nil, environment: ["DOJO_PANE": "p"]) == "p")
        #expect(Actor.resolve(flag: nil, environment: [:]) == "cli")
    }
}

@Suite struct ChangeLogTests {
    private func store() throws -> (URL, Mutator) {
        let dir = scratch()
        try importing("## R1 - One\n\n- [ ] **R1.1 Alpha**\n  - [ ] R1.1.1 Task.\n- [ ] R1.2 Beta.\n\n## S1 - Two\n").write(to: dir, readOnly: false)
        return (dir, try testMutator(dir: dir, actor: "tester", today: { "2026-11-05" }, now: { "2026-11-05T10:00:00Z" }))
    }

    private func change(_ entry: LogEntry?, _ id: String, _ field: String) -> FieldChange? {
        entry?.changes.first { $0.id == id && $0.field == field }
    }

    @Test func aStatusChangeIsOneLineWithBeforeAndAfter() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.setStatus("R1.1", .done)
        let entries = ChangeLog.read(dir)
        #expect(entries.count == 1)
        let entry = entries.first
        #expect(entry?.time == "2026-11-05T10:00:00Z")
        #expect(entry?.actor == "tester")
        #expect(entry?.op == "set_status")
        #expect(entry?.ids == ["R1.1"])
        #expect(change(entry, "R1.1", "status") == FieldChange(id: "R1.1", field: "status", before: .text("open"), after: .text("done")))
        #expect(change(entry, "R1.1", "closed") == FieldChange(id: "R1.1", field: "closed", before: nil, after: .text("2026-11-05")))
        let text = String(decoding: try Data(contentsOf: dir.appendingPathComponent("log/2026-11.jsonl")), as: UTF8.self)
        #expect(text.filter { $0 == "\n" }.count == 1)
    }

    @Test func aBodyEditKeepsThePreviousBodyWhole() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        let previous = mutator.store.item("R1.2")!.body
        try mutator.edit("R1.2", ItemEdit(body: "New line one\nline two\n"))
        let entry = ChangeLog.read(dir).first
        #expect(change(entry, "R1.2", "body")?.before == .text(previous))
        #expect(change(entry, "R1.2", "body")?.after == .text("New line one\nline two\n"))
    }

    @Test func listsAndCreatesAndMovesAreLogged() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.link("R1.1", .related, "R1.2")
        #expect(change(ChangeLog.read(dir).first, "R1.1", "related")?.after == .list(["R1.2"]))
        let created = try mutator.create(parent: "R1", title: "New")
        let entry = ChangeLog.read(dir).first
        #expect(entry?.op == "create")
        #expect(change(entry, created.createdID!, "title")?.before == nil)
        #expect(change(entry, created.createdID!, "title")?.after == .text("New"))
        try mutator.move("R1.1", parent: "S1")
        let moved = ChangeLog.read(dir).first
        #expect(moved?.op == "move")
        #expect(Set(moved?.ids ?? []) == ["R1.1", "R1.1.1"])
        #expect(change(moved, "R1.1", "parent")?.after == .text("S1"))
        #expect(change(moved, "R1.1.1", "project")?.before == .text("R"))
        #expect(change(moved, "R1.1.1", "project")?.after == .text("S"))
    }

    @Test func aNewProjectIsLogged() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.createProject("AB", title: "Alpha")
        #expect(ChangeLog.read(dir).first?.op == "create_project")
    }

    @Test func undoAndRedoAreOperationsOfTheirOwn() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        var history = EditHistory()
        history.record(try mutator.setStatus("R1.1", .done))
        try history.undo(with: &mutator)
        try history.redo(with: &mutator)
        let entries = ChangeLog.read(dir)
        #expect(entries.map(\.op) == ["redo set_status", "undo set_status", "set_status"])
        #expect(change(entries[1], "R1.1", "status") == FieldChange(id: "R1.1", field: "status", before: .text("done"), after: .text("open")))
    }

    @Test func nothingIsLoggedWhenNothingChangedOrARefusal() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.setReviewed("R1.1", false)
        #expect(throws: MutationError.self) { try mutator.setStatus("R1.1", .killed) }
        #expect(ChangeLog.read(dir).isEmpty)
    }

    @Test func theStoreLoadsAndChecksWithTheLogMissingOrBroken() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.setStatus("R1.1", .done)
        try Data("not json\n{\"half\":".utf8).write(to: dir.appendingPathComponent("log/2026-10.jsonl"))
        #expect(ChangeLog.read(dir).count == 1)
        #expect(try Store.load(dir).check().errors.isEmpty)
        try FileManager.default.removeItem(at: dir.appendingPathComponent("log"))
        #expect(ChangeLog.read(dir).isEmpty)
        #expect(try Store.load(dir).check().errors.isEmpty)
    }

    @Test func aLogThatCannotBeWrittenDoesNotStopTheChange() throws {
        var (dir, mutator) = try store()
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("in the way".utf8).write(to: dir.appendingPathComponent("log"))
        try mutator.setStatus("R1.1", .done)
        #expect(mutator.store.item("R1.1")?.status == .done)
        #expect(mutator.logFailure != nil)
    }

    @Test func readingFiltersByItemDateAndLimitLatestFirst() throws {
        let dir = scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        func entry(_ time: String, _ id: String) -> LogEntry {
            LogEntry(time: time, actor: "a", op: "edit", ids: [id], changes: [])
        }
        for item in [entry("2026-10-01T00:00:00Z", "R1"), entry("2026-11-01T00:00:00Z", "R2"), entry("2026-11-02T00:00:00Z", "R1")] {
            try ChangeLog.append(item, to: dir)
        }
        #expect(ChangeLog.read(dir).map(\.time) == ["2026-11-02T00:00:00Z", "2026-11-01T00:00:00Z", "2026-10-01T00:00:00Z"])
        #expect(ChangeLog.read(dir, id: "R1").count == 2)
        #expect(ChangeLog.read(dir, since: "2026-11-01").count == 2)
        #expect(ChangeLog.read(dir, limit: 1).map(\.id) == ["R1"])
    }

    @Test func aNewItemIsOneLineAndAnItemFilterApplies() {
        let created = LogEntry(time: "t", actor: "a", op: "create", ids: ["R1"], changes: [
            FieldChange(id: "R1", field: "id", before: nil, after: .text("R1")),
            FieldChange(id: "R1", field: "title", before: nil, after: .text("New")),
        ])
        #expect(ChangeLog.lines(created) == ["R1 title: New"])
        let moved = LogEntry(time: "t", actor: "a", op: "move", ids: ["R1", "R2"], changes: [
            FieldChange(id: "R1", field: "parent", before: .text("A"), after: .text("B")),
            FieldChange(id: "R2", field: "project", before: .text("R"), after: .text("S")),
        ])
        #expect(ChangeLog.lines(moved, id: "R2") == ["project: R to S"])
        #expect(ChangeLog.lines(moved).count == 2)
    }

    @Test func entriesReadWell() {
        #expect(ChangeLog.describe(FieldChange(id: "R1", field: "status", before: .text("open"), after: .text("done"))) == "status: open to done")
        #expect(ChangeLog.describe(FieldChange(id: "R1", field: "body", before: .text("abc"), after: .text("abcd"))) == "body: 3 characters to 4 characters")
        #expect(ChangeLog.describe(FieldChange(id: "R1", field: "related", before: .list(["R2"]), after: nil)) == "related: [R2] removed")
        let entry = LogEntry(time: "2026-11-05T10:15:30Z", actor: "owner", op: "edit", ids: ["R1"], changes: [])
        #expect(ChangeLog.headline(entry) == "2026-11-05 10:15 owner edit R1")
    }
}

private extension LogEntry {
    var id: String { ids.first ?? "" }
}
