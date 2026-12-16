import Foundation
import Testing
@testable import BockaCore

/// Every fixture is invented; each reproduces one shape of a plan, never its content.
@Suite struct ImporterTests {
    /// A plan's own list of its projects, for a fixture that names more of them than it has headings for.
    private let listed = "\n## Projects\n\n- R: One\n- S: Two\n- H: Three\n"

    @Test func spansReproduceTheSourceWhateverItsLineEndings() throws {
        let fixtures = [
            "# Plan\n\nintro\n\n## R1 - One\n\nGoal.\n\n- [ ] **R1.1 A** (M).\n  more\n",
            "## R1 - No preamble and no final newline",
            "intro with no heading\n\n## R1 - One\n",
            "# Plan\r\n\r\n## R1 - One\r\n- [ ] **R1.1 A.**\r\n",
            "\n\n\n",
            "# Emoji \u{1F464}\n\n## R1 - \u{26D4}\n\n\tcaf\u{E9} cafe\u{301}\n",
        ]
        for text in fixtures {
            let result = try importing(text)
            let accounting = try result.accountingFromDisk(source: text)
            #expect(accounting.passed, "\(accounting.problems)")
            #expect(accounting.bytes == text.utf8.count)
        }
    }

    @Test func invalidUTF8IsRefused() {
        #expect(throws: FrontMatterError.self) { try Importer.run(source: [0x23, 0xFF, 0x0A], commit: "c") }
    }

    @Test func aDefinitionComesFromAHeadingABoldLeadOrACheckboxLeadOnly() throws {
        let text = """
        # Plan

        Prose naming R1.9 first.

        ## R1 - One

        - [ ] **R1.1 Bold lead**
          R1.8 starts a wrapped line and is only a mention.
        - [ ] R1.2 Checkbox lead (S).
        **R1.3 Bold with no bullet.**
        1. **R1.7 in a numbered list** is a mention.

        """
        let result = try importing(text)
        #expect(result.items.filter { $0.kind != .project }.map(\.id) == ["R1", "R1.1", "R1.2", "R1.3"])
        #expect(result.item("R1.1")?.mentions == ["R1.8"])
        #expect(result.item("R1.3")?.mentions == ["R1.7"])
        #expect(result.item("R1.2")?.size == "S")
        #expect(result.item("R1.1")?.title == "Bold lead")
    }

    @Test func fieldsAreReadFromTheItem() throws {
        let text = """
        ## R1 - One

        - [~] \u{23F8}\u{FE0F} **R1.1 Held and partly done** (2026-01-01, some note; M-L).
        - [x] R1.2 \u{1F464} Owner work: more text.
        - [ ] \u{26D4} **R1.3** the title follows the bold ID.

        """
        let result = try importing(text)
        let a = try #require(result.item("R1.1"))
        #expect(a.status == .partial)
        #expect(a.markers == ["hold"])
        #expect(a.size == "M-L")
        #expect(a.kind == .category)
        #expect(a.reviewed == false)
        #expect(a.sourceCommit == "abc123")
        #expect(a.sourceLines == LineSpan(start: 3, end: 3))
        #expect(a.body.hasPrefix("- [~]"))
        let b = try #require(result.item("R1.2"))
        #expect(b.status == .done)
        #expect(b.markers == ["owner"])
        #expect(b.title == "Owner work")
        #expect(result.item("R1.3")?.markers == ["blocked"])
        #expect(result.item("R1.3")?.title == "the title follows the bold ID")
    }

    @Test func packedParagraphsMakeEmptyChildrenHeldByTheSpanOwner() throws {
        let text = """
        ## R5 - Context

        - [ ] **R5.2 Placement.** [ ] R5.2.1 First task: more (M). [ ] R5.2.2 = R4.6. [ ] **R5.2.3 Bold task**
          (sweep item 4, M-L): long tail naming R9.9. [x] R5.2.4 DONE 2026-01-01.
        - [ ] R5.3 Define the family. [ ] R5.4 A sibling in the same paragraph.

        """
        let result = try importing(text)
        let child = try #require(result.item("R5.2.2"))
        #expect(child.body.isEmpty)
        #expect(child.definedIn == "R5.2")
        #expect(child.parent == "R5.2")
        #expect(child.mentions == ["R4.6"])
        #expect(child.title == "= R4.6")
        #expect(result.item("R5.2.1")?.title == "First task")
        #expect(result.item("R5.2.1")?.size == "M")
        #expect(result.item("R5.2.3")?.title == "Bold task")
        #expect(result.item("R5.2.3")?.size == "M-L")
        #expect(result.item("R5.2.3")?.sourceLines == LineSpan(start: 3, end: 4))
        #expect(result.item("R5.2.4")?.status == .done)
        // The holder keeps the text and every reference in it, but a definition is not a mention.
        let holder = try #require(result.item("R5.2"))
        #expect(holder.body.contains("R5.2.3"))
        #expect(holder.mentions == ["R4.6", "R9.9"])
        // defined_in is the holder of the text; the parent still comes from the dotted ID.
        let sibling = try #require(result.item("R5.4"))
        #expect(sibling.definedIn == "R5.3")
        #expect(sibling.parent == "R5")
        #expect(result.entries(.inlineDefinition).count == 5)
        #expect(try result.accountingFromDisk(source: text).passed)
    }

    @Test func aMissingIntermediateFallsToTheNearestAncestorWithNoPlaceholder() throws {
        let text = """
        ## S2 - Two

        - [ ] **S2.9 Story**
          - [ ] **S2.9.4.1 Deep.**
        - [ ] **S7.1 A segment with no heading**

        """
        let result = try importing(text)
        #expect(result.item("S2.9.4") == nil)
        #expect(result.item("S2.9.4.1")?.parent == "S2.9")
        #expect(result.item("S7") == nil)
        #expect(result.item("S7.1")?.parent == "S")
        #expect(result.entries(.missingIntermediate).map(\.id) == ["S2.9.4.1", "S7.1"])
        #expect(result.entries(.unusualKind).map(\.id) == ["S7.1"])
        #expect(store(of: result).check().errors.isEmpty)
    }

    @Test func theDottedIDBeatsThePhysicalPositionAndTheDisagreementIsRecorded() throws {
        let text = """
        ## R1 - One

        - [ ] **R1.1 Home**

        ## R2 - Two

        - [ ] **R1.2 Filed under the wrong segment**
        - [ ] **R2.1 Story**
          - [ ] **R3.1 Indented under a stranger**

        # HANDBOOK segment

        - [ ] S1.1 Under a section of another project.

        ## S1 - Later

        - [ ] R2.1.1b Letter suffix.

        """
        let result = try importing(text)
        #expect(result.item("R1.2")?.parent == "R1")
        #expect(result.item("R1.2")?.project == "R")
        #expect(result.item("S1.1")?.parent == "S1")
        #expect(result.item("S1.1")?.project == "S")
        #expect(result.item("R3.1")?.parent == "R")
        #expect(result.item("R2.1.1b")?.parent == "R2.1")
        #expect(Set(result.entries(.position).map(\.id)) == ["R1.2", "S1.1", "R2.1.1b"])
        #expect(result.entries(.letterSuffix).map(\.id) == ["R2.1.1b"])
    }

    @Test func aDoneChildUnderAnOpenStoryIsCarriedAndRegistered() throws {
        let text = "## R1 - One\n\n- [ ] **R1.1 Story**\n  - [x] R1.1.1 Finished.\n  - [ ] R1.1.2 Not yet.\n"
        let result = try importing(text)
        #expect(result.item("R1.1.1")?.status == .done)
        #expect(result.entries(.doneUnderOpen).map(\.id) == ["R1.1.1"])
    }

    @Test func aSecondDefinitionIsARealItemUnderAProvisionalKey() throws {
        let text = """
        ## R13 - Thirteen

        - \u{26D4} R13.1 **First claimant** (L).
        - [ ] **R13.2 Reader** waits on R13.1 and names R13.1.

        - [ ] **R13.1 Second claimant** (S).

        """
        let result = try importing(text)
        let first = try #require(result.item("R13.1"))
        #expect(first.conflictsWith == nil)
        #expect(first.title == "First claimant")
        let second = try #require(result.item("R13.1~L6"))
        #expect(second.conflictsWith == "R13.1")
        #expect(second.parent == "R13")
        #expect(second.title == "Second claimant")
        #expect(second.size == "S")
        #expect(!second.body.isEmpty)
        #expect(second.rank > first.rank)
        // Both members know about the pair, and the mention stays on the bare ID, registered.
        let store = store(of: result)
        #expect(store.conflicts(of: "R13.1") == ["R13.1~L6"])
        #expect(store.conflicts(of: "R13.1~L6") == ["R13.1"])
        #expect(result.item("R13.2")?.mentions == ["R13.1"])
        #expect(result.entries(.conflict).map(\.id) == ["R13.1~L6"])
        #expect(result.entries(.ambiguousMention).map(\.id) == ["R13.2"])
        // A warning in this iteration, not a failure.
        let check = store.check()
        #expect(check.errors.isEmpty)
        #expect(check.conflicts.count == 1)
        #expect(check.warnings.count == 1)
        #expect(try result.accountingFromDisk(source: text).passed)
    }

    @Test func aProvisionalKeySurvivesTheDiskAndItsFileName() throws {
        let result = try importing("## R1 - One\n\n- [ ] R1.1 A.\n- [ ] R1.1 B.\n")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try result.write(to: dir)
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("items/R/R1.1~L4.md").path))
        let loaded = try Store.load(dir)
        #expect(loaded.check().errors.isEmpty)
        #expect(loaded.check().conflicts.count == 1)
    }

    @Test func aRangeLeadIsANoteAndNotADefinitionOfItsFirstID() throws {
        let text = """
        ## R7 - Seven

        - [ ] **R7.16-R7.18 A group of three** (owner).
          Shared text.
          - [ ] **R7.16 The real one** (S-M).

        """
        let result = try importing(text)
        #expect(result.item("R7.16")?.title == "The real one")
        #expect(result.items.filter { $0.conflictsWith != nil }.isEmpty)
        #expect(result.item("R7.16")?.parent == "R7")
        #expect(result.item("R7.16")?.definedIn == nil)
        #expect(result.entries(.position).isEmpty)
        #expect(result.notes.map(\.title) == ["R7.16-R7.18 A group of three"])
        #expect(result.entries(.groupHeader).count == 1)
        #expect(try result.accountingFromDisk(source: text).passed)
    }

    @Test func nonItemContentBecomesNotesAndADefinitionInAParkedSectionIsStillAnItem() throws {
        let text = """
        # Plan

        ## NOW

        - **State of R1.5.** A bold lead that does not start with an ID is prose. See R1.1.

        ## R1 - One

        - [ ] R1.1 Item.

        ### A subheading with no ID

        Prose.

        - [ ] R1.2 Still in the segment.

        ## Parked backlog

        Words.

        - [ ] **S3.9 The one exception.**

        ## Archive

        - [archive/a.md](archive/a.md)

        """
        let result = try importing(text + listed)
        #expect(result.notes.map(\.name) == ["01-plan", "02-now", "03-a-subheading-with-no-id", "04-parked-backlog", "05-archive", "06-projects"])
        #expect(result.item("S3.9")?.parent == "S")
        #expect(result.item("R1.2")?.parent == "R1")
        #expect(result.entries(.position).isEmpty)
        #expect(try result.accountingFromDisk(source: text + listed).passed)
    }

    @Test func theProjectsAreTheOnesThePlanListsWithItsTitles() throws {
        let text = """
        # Plan

        ## Projects

        The work is split in three.

        - W: Website
        - APP: Phone app
        - E: Empty for now
        - W: A second line for a letter is not read
        - [ ] W: nor is a checkbox
        - lower: nor this

        ## W1 - One

        - [ ] **W1.1 Alpha** naming APP2.3 and E4.

        ## APP2 - Two

        - [ ] APP2.3 Beta.

        ## R1 - No project of this plan

        - [ ] **R1.1 Left out**

        """
        let result = try importing(text)
        let projects = result.items.filter { $0.kind == .project }
        #expect(projects.map(\.id) == ["W", "APP", "E"])
        #expect(projects.map(\.title) == ["Website", "Phone app", "Empty for now"])
        #expect(projects.map(\.rank) == [10, 20, 30])
        #expect(result.item("W")?.parent == nil)
        #expect(result.item("W1")?.parent == "W")
        #expect(result.item("W1")?.kind == .segment)
        #expect(result.item("APP2.3")?.parent == "APP2")
        #expect(result.item("APP2.3")?.project == "APP")
        #expect(result.item("W1.1")?.mentions == ["APP2.3"])
        // A heading under other letters is registered and kept as a note, as before
        #expect(result.item("R1") == nil && result.item("R1.1") == nil)
        #expect(result.entries(.unknownProject).map(\.line) == [22])
        #expect(result.notes.contains { $0.title == "Projects" })
        #expect(store(of: result).check().errors.isEmpty)
        #expect(try result.accountingFromDisk(source: text).passed)
    }

    @Test func aPlanThatListsNoProjectsHasTheOnesItsSegmentHeadingsName() throws {
        let text = "# Plan\n\n## R1 - One\n\n- [ ] R1.1 A, naming Q2.1 and Z3.1.\n\n### Q2 - Two\n\n- [ ] Q2.1 B.\n\n## DH3\n"
        let result = try importing(text)
        let projects = result.items.filter { $0.kind == .project }
        #expect(projects.map(\.id) == ["R", "Q", "DH"])
        #expect(projects.map(\.title) == ["R", "Q", "DH"])
        #expect(result.item("R1")?.parent == "R")
        #expect(result.item("Q2.1")?.project == "Q")
        #expect(result.item("DH3")?.parent == "DH")
        #expect(result.item("R1.1")?.mentions == ["Q2.1"])
        #expect(result.entries(.unknownProject).isEmpty)
        #expect(try result.accountingFromDisk(source: text).passed)
    }

    @Test func aProjectsHeadingWithNoListLeavesTheHeadingsToNameThem() throws {
        let result = try importing("## Projects\n\nNone listed yet.\n\n## R1 - One\n")
        #expect(result.items.filter { $0.kind == .project }.map(\.id) == ["R"])
    }

    @Test func rankFollowsSourceOrderPerParent() throws {
        let result = try importing("## R1 - One\n\n- [ ] R1.2 B.\n- [ ] R1.1 A.\n## R2 - Two\n- [ ] R2.1 C.\n")
        #expect(result.item("R1.2")?.rank == 10)
        #expect(result.item("R1.1")?.rank == 20)
        #expect(result.item("R2")?.rank == 20)
        #expect(result.item("R2.1")?.rank == 10)
    }

    @Test func anIDShapedWordInAnUnknownSegmentIsDroppedAndRegistered() throws {
        let text = "## H7 - Seven\n\n- [ ] H7.1 Runs on an H100 card and H9, not H8; see H6.2 and H6.\n"
        let result = try importing(text)
        #expect(result.item("H7.1")?.mentions == ["H6.2", "H6"])
        #expect(Set(result.entries(.droppedToken).map { String($0.detail.prefix(while: { $0 != ":" })) }) == ["H100", "H9", "H8"])
    }

    private func archive(_ text: String, _ name: String = "a.md") -> ArchiveFile {
        ArchiveFile(name: name, bytes: Array(text.utf8))
    }

    @Test func aBareRetiredIDIsAMentionAndAHardwareNameIsNot() throws {
        let text = "## H7 - Seven\n\n- [ ] H7.1 Runs on an H100 card, under the H10 convention, and H9.\n"
        let result = try Importer.run(source: Array(text.utf8), commit: "c", archive: [archive("H10 wording, on an H100 and H200s.\n")])
        #expect(result.item("H7.1")?.mentions == ["H10"])
        #expect(result.retired.files == ["H10": ["a.md"]])
        #expect(Set(result.retiredScan.hardwareNames.keys) == ["H100", "H200s"])
        #expect(Set(result.entries(.droppedToken).map { String($0.detail.prefix(while: { $0 != ":" })) }) == ["H100", "H9"])
    }

    @Test func retiredMeansNamedByTheArchiveAndNotDefinedInThePlan() throws {
        let text = "## R1 - One\n\n- [ ] **R1.1 A.** [ ] R1.1.1 Packed.\n" + listed
        let files = [archive("R1.1 and R1.1.1 and R1.9, S4.2.\n", "a.md"), archive("R1.9 again, and S2.1-.3.\n", "b.md")]
        let result = try Importer.run(source: Array(text.utf8), commit: "c", archive: files)
        #expect(result.retired.files["R1.9"] == ["a.md", "b.md"])
        #expect(result.retired.files["S4.2"] == ["a.md"])
        #expect(result.retired.files["S2.2"] == ["b.md"])
        #expect(result.retired.files["S2.3"] == ["b.md"])
        #expect(result.retired.files["R1.1"] == nil)
        #expect(result.retired.files["R1.1.1"] == nil)
        #expect(result.retiredScan.liveIDs == 2)
        #expect(store(of: result).check().errors.isEmpty)
    }

    @Test func theArchiveDoesNotChangeTheSpans() throws {
        let text = "# P\n\n## R1 - One\n\n- [ ] R1.1 Names R1.9.\n"
        let result = try Importer.run(source: Array(text.utf8), commit: "c", archive: [archive("R1.9 closed.\n")])
        #expect(try result.accountingFromDisk(source: text).passed)
        #expect(result.items.count == 3)
    }

    @Test func aStatedSameAsIsALinkAndNothingElseIsTyped() throws {
        let text = """
        ## R4 - Four

        - [ ] R4.6 Real.
        - [ ] R4.7 = R4.6.
        - [ ] **R4.8 Pack.** [ ] R4.8.1 = R4.6. [ ] R4.8.2 = R4.6 and more words. [ ] R4.8.3 = R1.1.
        - [ ] R4.9 Blocked by R4.6, same as R4.6.

        """
        let result = try importing(text)
        #expect(result.item("R4.7")?.sameAs == ["R4.6"])
        #expect(result.item("R4.8.1")?.sameAs == ["R4.6"])
        #expect(result.item("R4.8.2")?.sameAs == [])
        #expect(result.item("R4.8.3")?.sameAs == [])
        #expect(result.item("R4.9")?.sameAs == [])
        #expect(result.item("R4.9")?.blockedBy == [])
        #expect(result.entries(.statedSameAs).count == 3)
        #expect(store(of: result).check().errors.isEmpty)
    }

    @Test func anImportWritesTheRetiredFileAndTheReadOnlyMarker() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let result = try Importer.run(source: Array("## R1 - One\n".utf8), commit: "c", archive: [archive("R2.2 closed.\n")])
        try result.write(to: dir)
        let loaded = try Store.load(dir)
        #expect(loaded.isReadOnly)
        #expect(!loaded.isTrial)
        #expect(loaded.retired.contains("R2.2"))
        // A second import replaces its own files.
        try result.write(to: dir)
    }

    @Test func anImportNeverReplacesAPlanThatCanBeEdited() throws {
        // An editable plan with no change log yet looks, file for file, like a previous import. Only
        // the READONLY marker says a folder is an import's own to replace.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let plan = try Importer.run(source: Array("## R1 - The owner's plan\n".utf8), commit: "c", archive: [])
        try plan.write(to: dir, readOnly: false)
        let other = try Importer.run(source: Array("## R1 - Something else\n## R2 - More\n".utf8), commit: "d", archive: [])
        #expect(throws: (any Error).self) { try other.write(to: dir) }
        #expect(throws: (any Error).self) { try other.write(to: dir, readOnly: false) }
        let after = try Store.load(dir)
        #expect(after.item("R1")?.title == "The owner's plan")
        #expect(after.item("R2") == nil)
        #expect(!after.isReadOnly)
    }

    @Test func anArchiveDirectoryIsReadSortedAndOnlyForMarkdown() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try Data("R1".utf8).write(to: dir.appendingPathComponent("b.md"))
        try Data("R2".utf8).write(to: dir.appendingPathComponent("sub/a.md"))
        try Data("R3".utf8).write(to: dir.appendingPathComponent("c.txt"))
        #expect(try ArchiveFile.read(dir).map(\.name) == ["b.md", "sub/a.md"])
        #expect(throws: FrontMatterError.self) { try ArchiveFile.read(dir.appendingPathComponent("missing")) }
    }

    @Test func thePlanFrozenIntoItsOwnArchiveIsNotCountedAndOlderSnapshotsAre() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let archive = dir.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: archive, withIntermediateDirectories: true)
        let plan = "## R1 - One\n\n- [ ] **R1.1 Alpha** naming R1.7.\n"
        let frozen = archive.appendingPathComponent("plan-2026-11-05.md")
        try Data(plan.utf8).write(to: frozen)
        try Data("Closed: R1.8\n".utf8).write(to: archive.appendingPathComponent("plan-2026-10-02-pre-prune.md"))
        try Data("Closed: R1.9\n".utf8).write(to: archive.appendingPathComponent("closed.md"))
        #expect(try ArchiveFile.read(archive, excluding: Array(plan.utf8)).map(\.name) == ["closed.md", "plan-2026-10-02-pre-prune.md"])
        let outcome = try ImportOutcome.run(plan: frozen, archive: archive, out: dir.appendingPathComponent("out"), readOnly: true, requireEmpty: true)
        #expect(outcome.archiveFiles == 2)
        #expect(outcome.result.retired.files.keys.sorted() == ["R1.8", "R1.9"])
    }

    private let unknownLetter = """
    ## R1 - One

    - [ ] **R1.1 Alpha**

    ## Z9 - Something

    Text.

    - [ ] **Z9.1 Lost**
      - [x] Z9.1.1 Also lost
    - [~] Z9.2 Partly

    ### Under it

    - [ ] **Z9.3 Further down**
    - [ ] A plain checkbox

    ## Y2

    ## Notes on things

    - [ ] **Z9.4 Under another heading**

    ## R2 - Two

    - [ ] **R2.1 Beta**

    ## Projects

    - R: The only project

    """

    @Test func aHeadingWithAnUnknownProjectLetterIsRegistered() throws {
        let result = try importing(unknownLetter)
        let entries = result.entries(.unknownProject)
        #expect(entries.map(\.line) == [5, 18])
        #expect(entries.first?.detail == "\"Z9 - Something\" names no project this importer knows. Kept as a note, with 4 item definitions under it left out of the outline.")
        #expect(entries.last?.detail == "\"Y2\" names no project this importer knows. Kept as a note, with 0 item definitions under it left out of the outline.")
        #expect(result.notes.contains { $0.title == "Z9 - Something" })
        #expect(result.item("Z9.1") == nil)
    }

    @Test func aRegisteredHeadingLeavesTheBytesAlone() throws {
        #expect(try importing(unknownLetter).accountingFromDisk(source: unknownLetter).passed)
    }

    @Test func aPlainHeadingIsNotRegistered() throws {
        #expect(try importing("## R1 - One\n\n## Notes\n\n### 2026 review\n\n## A heading - with a dash\n").entries(.unknownProject).isEmpty)
    }

    @Test func aWordInsideAnotherWordIsNotAMention() throws {
        let text = "## R1 - One\n\n- [ ] R1.1 Paths docs/R1.2.md, x-R1.3, R1.4xy, AR1.5 and v.R1.6 are not IDs, but `R1.7` and (R1.8) are.\n"
        #expect(try importing(text).item("R1.1")?.mentions == ["R1.7", "R1.8"])
    }

    @Test func elidedFormsAreExpandedOrReported() throws {
        let text = "## S1 - One\n\n- [ ] S1.1 See S1.9.9/.30/.31, R1.2/R1.3, R2.1-R2.2 and S1.4-.7.\n" + listed
        let result = try importing(text)
        #expect(result.item("S1.1")?.mentions == ["S1.9.9", "S1.9.30", "S1.9.31", "R1.2", "R1.3", "R2.1", "R2.2", "S1.4"])
        #expect(result.expandedMentions == 2)
        #expect(result.entries(.elidedRange).count == 1)
    }

    @Test func proseShapesAreRegistered() throws {
        let text = """
        ## R1 - One

        - R1.1 answered, no checkbox.
        - [ ] R1.2 Item (web S-M, app S).
          - [ ] a task with no number
          Held \u{1F464} here.

        Column-zero text after a blank line.

        """
        let result = try importing(text)
        #expect(result.entries(.noCheckbox).map(\.id) == ["R1.1"])
        #expect(result.item("R1.1")?.status == .open)
        #expect(result.entries(.sizeUnclear).map(\.id) == ["R1.2"])
        #expect(result.item("R1.2")?.size == nil)
        #expect(result.entries(.unnumberedCheckbox).map(\.id) == ["R1.2"])
        #expect(result.entries(.markerOffLead).map(\.id) == ["R1.2"])
        #expect(result.entries(.trailingProse).map(\.id) == ["R1.2"])
    }

    @Test func sizesAreReadAsWritten() {
        #expect(Importer.readSize(in: "Title (L).").size == "L")
        #expect(Importer.readSize(in: "Title (XL)").size == "XL")
        #expect(Importer.readSize(in: "(S/M) rest").size == "S/M")
        #expect(Importer.readSize(in: "(owner, 2026-01-01; M)").size == "M")
        #expect(Importer.readSize(in: "(sweep item 3, S once it\n  emits records)").size == "S")
        #expect(Importer.readSize(in: "(M, \\~2 weeks)").size == "M")
        #expect(Importer.readSize(in: "(Mandatory, Large)").size == nil)
        #expect(Importer.readSize(in: "no parenthesis M").size == nil)
    }

    @Test func aLongTitleIsCutAtAWordAndTheBodyIsNot() throws {
        let long = String(repeating: "word ", count: 40).trimmingCharacters(in: .whitespaces)
        let result = try importing("## R1 - One\n\n- [ ] **R1.1 \(long)**\n")
        let item = try #require(result.item("R1.1"))
        #expect(item.title.hasSuffix("word..."))
        #expect(item.title.count <= 113)
        #expect(item.body.contains(long))
        #expect(result.truncatedTitles == 1)
    }

    @Test func aNewImportReplacesAnOldOneAndRefusesAForeignDirectory() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try importing("## R1 - One\n").write(to: dir)
        try importing("## R2 - Two\n").write(to: dir)
        #expect(try Store.load(dir).item("R1") == nil)
        try Data("mine".utf8).write(to: dir.appendingPathComponent("keep.txt"))
        #expect(throws: FrontMatterError.self) { try importing("## R3 - Three\n").write(to: dir) }
        #expect(try Store.load(dir).item("R2") != nil)
    }

    @Test func theReportCarriesTheAccountingCountsAndRegister() throws {
        let text = "## R1 - One\n\n- [ ] R1.1 A.\n- [ ] R1.1 B naming R2.2.\n\n## Projects\n\n- R: Website\n"
        let result = try importing(text)
        let accounting = try result.accountingFromDisk(source: text)
        let report = result.report(accounting: accounting, check: store(of: result).check(),
                                   source: SourceInfo(commit: "abc123", localChanges: true), planName: "plan.md")
        #expect(report.contains("PASS."))
        #expect(report.contains("uncommitted changes"))
        #expect(report.contains("| R Website | 1 | 2 | 0 | 3 |"))
        #expect(report.contains("L4 R1.1~L4:"))
        #expect(report.contains("- R2.2: 1 item"))
        #expect(report.contains("## Retired IDs"))
        #expect(!report.contains("\u{2014}"))
    }
}
