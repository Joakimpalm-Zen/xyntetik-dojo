import Foundation
import Testing
@testable import BockaCore

/// The acceptance test of an import, on the sample plan committed in sample/: invented, and holding
/// one of every shape the importer registers. A fresh clone has it, so the test always runs.
private let sampleFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("sample")

/// A plan of your own, never copied here: BOCKA_PLAN=/path/to/plan.md swift test
private let ownPlan = ProcessInfo.processInfo.environment["BOCKA_PLAN"].map { URL(fileURLWithPath: $0) }

@Suite struct SamplePlanTests {
    private func roundTrip(_ result: ImportResult, source: [UInt8]) throws -> Store {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try result.write(to: dir)
        let store = try Store.load(dir)
        let accounting = Accounting.verify(store, source: source)
        #expect(accounting.passed, "\(accounting.problems)")
        #expect(accounting.bytes == source.count)
        #expect(store.check().errors.isEmpty)
        return store
    }

    @Test func theSamplePlanSurvivesTheRoundTripByteForByte() throws {
        let source = [UInt8](try Data(contentsOf: sampleFolder.appendingPathComponent("plan.md")))
        let archive = try ArchiveFile.read(sampleFolder.appendingPathComponent("archive"), excluding: source)
        let result = try Importer.run(source: source, commit: "test", archive: archive)
        let store = try roundTrip(result, source: source)
        #expect(store.item("R1.1")?.markers == ["owner"])
        #expect(store.check().conflicts.count == 1)
    }

    /// The sample is the fixture for the whole register: a shape nobody wrote into it is a shape no
    /// acceptance test reads.
    @Test func theSamplePlanHoldsEveryShapeTheImporterRegisters() throws {
        let source = [UInt8](try Data(contentsOf: sampleFolder.appendingPathComponent("plan.md")))
        let archive = try ArchiveFile.read(sampleFolder.appendingPathComponent("archive"), excluding: source)
        let result = try Importer.run(source: source, commit: "test", archive: archive)
        let missing = Ambiguity.Category.allCases.filter { category in !result.ambiguities.contains { $0.category == category } }
        #expect(missing.isEmpty, "no entry of: \(missing.map(\.rawValue))")
        #expect(result.expandedMentions > 0)
        #expect(result.truncatedTitles > 0)
        #expect(result.retired.files.keys.sorted() == ["R1.9", "R4", "R4.1", "R4.2", "S3.1", "S3.2", "S3.3"])
        #expect(result.retiredScan.liveIDs > 0)
        #expect(Set(result.retiredScan.hardwareNames.keys) == ["H100"])
    }

    @Test(.enabled(if: ownPlan != nil, "set BOCKA_PLAN to a Markdown plan of your own"))
    func aPlanOfYourOwnSurvivesTheRoundTripByteForByte() throws {
        let source = [UInt8](try Data(contentsOf: try #require(ownPlan)))
        _ = try roundTrip(try Importer.run(source: source, commit: "test"), source: source)
    }
}

extension SamplePlanTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BOCKA_ROUNDTRIP_STORE"] != nil,
                   "set BOCKA_ROUNDTRIP_STORE to a scratch copy of a plan folder"))
    func everyStoredItemAndNoteRendersToTheSameBytes() throws {
        let path = try #require(ProcessInfo.processInfo.environment["BOCKA_ROUNDTRIP_STORE"])
        let dir = URL(fileURLWithPath: path)
        let store = try Store.load(dir)
        #expect(store.loadErrors.isEmpty)
        for item in store.items {
            let bytes = [UInt8](try Data(contentsOf: dir.appendingPathComponent(store.path(of: item))))
            #expect(try item.rendered() == bytes, "item round trip: \(item.id)")
        }
        for note in store.notes {
            let bytes = [UInt8](try Data(contentsOf: dir.appendingPathComponent("notes/\(note.name).md")))
            #expect(try note.rendered() == bytes, "note round trip: \(note.name)")
        }
    }
}
