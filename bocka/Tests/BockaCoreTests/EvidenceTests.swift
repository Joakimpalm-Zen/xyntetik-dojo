import Foundation
import Testing
@testable import BockaCore

/// Typed proof on close. The words are checked by kind; the rule that a done needs proof is the
/// agent surface's (the CLI sets `requiresEvidence`), so the owner's Done in the app is the owner's word.
@Suite struct EvidenceTests {
    @Test func theKindsAreChecked() {
        for good in ["pr:633", "pr:xyntetik-bocka#50", "commit:b3e87703", "commit:runner@b3e8770312ab",
                     "test:make-test", "test:tests/test_recommend.py", "file:docs/report.md", "none"] {
            #expect(Evidence.problem(with: [good]) == nil, "\(good)")
        }
        for bad in ["pr:", "pr:abc", "commit:xyz", "commit:b3e8", "test:", "file:", "url:https", "633", "none:why"] {
            #expect(Evidence.problem(with: [bad]) != nil, "\(bad)")
        }
        #expect(Evidence.problem(with: ["none", "pr:1"]) != nil, "none stands alone")
    }

    private func scratch() throws -> (URL, Mutator) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-ev-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try StoreFolder.create(at: dir, name: "Evidence")
        var m = try testMutator(dir: dir, actor: "worker")
        try m.createProject("T", title: "Test")
        try m.create(parent: "T", title: "One")
        try m.create(parent: "T", title: "Two")
        return (dir, m)
    }

    @Test func anAgentsDoneNeedsProofAndTheMessageSaysWhatToAdd() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.requiresEvidence = true
        do {
            try m.setStatus("T1", .done)
            Issue.record("a done without evidence was taken")
        } catch {
            let text = "\(error)"
            #expect(text.contains("T1 done needs evidence") && text.contains("evidence=pr:<n>") && text.contains("evidence=none"), "\(text)")
        }
        try m.setStatus("T1", .done, evidence: ["pr:633", "commit:b3e87703"])
        #expect(m.store.item("T1")?.evidence == ["pr:633", "commit:b3e87703"])
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.evidenceFormat)
        // no proof to give is said, with why
        #expect(throws: MutationError.self) { try m.setStatus("T2", .done, evidence: ["none"]) }
        try m.setStatus("T2", .done, note: "decided in the owner's pick", evidence: ["none"])
        #expect(m.store.item("T2")?.evidence == ["none"])
    }

    @Test func otherClosesAndTheOwnerNeedNoProof() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        m.requiresEvidence = true
        try m.setStatus("T1", .killed, note: "the kill number missed")
        #expect(m.store.item("T1")?.evidence == [])
        m.requiresEvidence = false   // the app writes as the owner
        try m.setStatus("T2", .done)
        #expect(m.store.item("T2")?.status == .done)
    }

    @Test func proofCanBeAddedLaterAndReadsBack() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.setStatus("T1", .done)
        try m.edit("T1", ItemEdit(evidence: ["pr:7"]))
        let reread = try Store.load(dir)
        #expect(reread.item("T1")?.evidence == ["pr:7"])
        #expect(throws: MutationError.self) { try m.edit("T1", ItemEdit(evidence: ["pr:seven"])) }
        // evidence belongs to a done item
        #expect(throws: MutationError.self) { try m.edit("T2", ItemEdit(evidence: ["pr:7"])) }
    }
}
