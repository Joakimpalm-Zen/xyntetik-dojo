import Foundation
import Testing
@testable import BockaCore

private func item(_ id: String, _ title: String, _ kind: ItemKind = .category, project: String = "H", parent: String? = "H1", rank: Int,
                  change: (inout Item) -> Void = { _ in }) -> Item {
    var made = Item(id: id, title: title, kind: kind, project: project, parent: parent, rank: rank, reviewed: true)
    change(&made)
    return made
}

private let store = Store(items: [
    item("H", "Handbook", .project, parent: nil, rank: 10),
    item("R", "Website", .project, project: "R", parent: nil, rank: 20),
    item("R1", "Engine", .segment, project: "R", parent: "R", rank: 10),
    item("R1.1", "Tied path", project: "R", parent: "R1", rank: 10),
    item("H1", "Lab", .segment, parent: "H", rank: 10),
    item("H1.1", "Ready one", rank: 10) {
        $0.size = "S"
        $0.body = "Line one\n\n  indented, with an end space \n\n"
    },
    item("H1.2", "Partial one", rank: 20) {
        $0.status = .partial
        $0.statusNote = "the rest"
    },
    item("H1.3", "Held one", rank: 30) { $0.hold = "no box" },
    item("H1.4", "Blocked outside", rank: 40) { $0.blockedBy = ["R1.1"] },
    item("H1.5", "Blocked inside", rank: 50) { $0.blockedBy = ["H1.1"] },
    item("H1.6", "Owner one", rank: 60) { $0.ownerDecision = "Which box?" },
    item("H1.7", "Held parent", rank: 70) { $0.hold = "later" },
    item("H1.7.1", "Inherits", .assignment, parent: "H1.7", rank: 10),
    item("H1.7.2", "Text elsewhere", .assignment, parent: "H1.7", rank: 20) { $0.definedIn = "H1.1" },
    item("H1.8", "Fresh close", rank: 80) {
        $0.status = .done
        $0.closed = "2026-11-01"
    },
    item("H1.9", "Old close", rank: 90) {
        $0.status = .done
        $0.closed = "2026-09-01"
    },
])

private let log = [
    LogEntry(time: "2026-11-05T10:00:00Z", actor: "owner", op: "edit", ids: ["H1.1"], changes: []),
    LogEntry(time: "2026-11-06T10:00:00Z", actor: "owner", op: "edit", ids: ["R1.1"], changes: []),
]

private let golden = """
Generated from the plan of record (project H, Handbook) as of 2026-11-05T10:00:00Z. Edits belong in the plan, through the coordinator, not in this text.

- H1 Lab
  - H1.1 Ready one (S): ready
    Line one

      indented, with an end space
  - H1.2 Partial one: partial: the rest; ready
  - H1.3 Held one: held: no box
  - H1.4 Blocked outside: blocked by R1.1 Tied path
  - H1.5 Blocked inside: blocked by H1.1
  - H1.6 Owner one: needs the owner: Which box?
  - H1.7 Held parent: held: later
    - H1.7.1 Inherits: held by H1.7
    - H1.7.2 Text elsewhere: held by H1.7
      The text is in H1.1.

### Closed recently

- H1.8 done: Fresh close

"""

@Suite struct ExportRenderTests {
    @Test func theFullOutputMatches() {
        #expect(Export.render(store, log: log, options: ExportOptions(project: "H", bodies: true)).text == golden)
    }

    @Test func aSecondRunIsByteIdentical() {
        let options = ExportOptions(project: "H", bodies: true)
        #expect(Export.render(store, log: log, options: options) == Export.render(store, log: log, options: options))
    }

    @Test func noLineEndsInWhitespaceAndTheTextEndsInOneNewline() {
        let text = Export.render(store, log: log, options: ExportOptions(bodies: true)).text
        #expect(text.hasSuffix("\n") && !text.hasSuffix("\n\n"))
        #expect(!text.components(separatedBy: "\n").contains { $0.last?.isWhitespace == true })
    }

    @Test func withoutBodiesOnlyTheOutlineIsPrinted() {
        let text = Export.render(store, log: log, options: ExportOptions(project: "H")).text
        #expect(!text.contains("Line one"))
        #expect(!text.contains("The text is in"))
    }

    @Test func allProjectsPrintEachProjectAndTheInScopeDependencyLosesItsTitle() {
        let text = Export.render(store, log: log).text
        #expect(text.contains("(all projects) as of 2026-11-06T10:00:00Z"))
        #expect(text.contains("\n- H Handbook\n  - H1 Lab\n"))
        #expect(text.contains("\n- R Website\n  - R1 Engine\n    - R1.1 Tied path: ready\n"))
        #expect(text.contains("H1.4 Blocked outside: blocked by R1.1\n"))
    }

    @Test func asOfFallsBackToTheNewestClosingDateThenToNoDate() {
        #expect(Export.render(store, log: [], options: ExportOptions(project: "H")).text.hasPrefix("Generated from the plan of record (project H, Handbook) as of 2026-11-01."))
        let dateless = Store(items: [item("H", "Handbook", .project, parent: nil, rank: 10), item("H1", "Lab", .segment, parent: "H", rank: 10)])
        let text = Export.render(dateless, log: [], options: ExportOptions(project: "H")).text
        #expect(text.hasPrefix("Generated from the plan of record (project H, Handbook). Edits"))
    }

    @Test func closedDaysSetsTheWindow() {
        #expect(!Export.render(store, log: log, options: ExportOptions(project: "H", closedDays: 3)).text.contains("Closed recently"))
        let wide = Export.render(store, log: log, options: ExportOptions(project: "H", closedDays: 90)).text
        #expect(wide.contains("- H1.8 done: Fresh close\n- H1.9 done: Old close\n"))
    }

    @Test func aHolderLeftOutByRunsOnGivesItsReason() {
        let filtered = Store(items: store.items.map { current in
            var next = current
            if next.id == "H1.7" { next.runsOn = ["lab"] }
            return next
        })
        let text = Export.render(filtered, log: log, options: ExportOptions(project: "H", runsOn: "mac")).text
        #expect(!text.contains("H1.7 Held parent"))
        #expect(text.contains("  - H1.7.1 Inherits: held by H1.7: later\n"))
        #expect(text.contains(", items that run on mac or anywhere)"))
    }

    @Test func aContainerSaysWhatItCarriesAndNoReadiness() {
        let plain = Export.render(store, log: log, options: ExportOptions(project: "H")).text
        #expect(plain.contains("\n- H1 Lab\n"))
        let all = Store(items: store.items.map { current in
            var next = current
            if next.id == "H1.7" {
                next.blockedBy = ["R1.1"]
                next.ownerAction = "Sign it"
            }
            return next
        })
        #expect(Export.render(all, log: log, options: ExportOptions(project: "H")).text
            .contains("H1.7 Held parent: held: later; blocked by R1.1 Tied path; needs the owner: Sign it\n"))
    }

    @Test func everyBlockerIsNamed() {
        let two = Store(items: store.items.map { current in
            var next = current
            if next.id == "H1.5" { next.blockedBy = ["H1.1", "H1.6"] }
            return next
        })
        #expect(Export.render(two, log: log, options: ExportOptions(project: "H")).text.contains("H1.5 Blocked inside: blocked by H1.1, H1.6\n"))
    }

    @Test func aClaimedItemSaysWhoHasIt() {
        let claimed = Store(items: store.items.map { current in
            var next = current
            if next.id == "H1.1" {
                next.claimedBy = "lab-1"
                next.claimed = "2026-11-05"
            }
            return next
        })
        #expect(Export.render(claimed, log: log, options: ExportOptions(project: "H")).text.contains("- H1.1 Ready one (S): in progress: lab-1\n"))
    }

    @Test func aPlanWithNothingOpenSaysSo() {
        let empty = Store(items: [item("H", "Handbook", .project, parent: nil, rank: 10)])
        #expect(Export.render(empty, log: []).text.contains("Nothing is open."))
    }
}

@Suite struct ExportIntoTests {
    private let output = ExportOutput(lines: [.init(text: "one", item: nil), .init(text: "two", item: "H1")])

    private func bytes(_ text: String) -> [UInt8] { Array(text.utf8) }

    private func refusal(_ text: String, _ output: ExportOutput? = nil) -> String? {
        do {
            _ = try Export.splice(output ?? self.output, into: bytes(text), name: "Q.md")
            return nil
        } catch {
            return "\(error)"
        }
    }

    @Test func onlyTheTextBetweenTheMarkersChanges() throws {
        let file = "above\n\(Export.begin)\nold\n\(Export.end)\nbelow, no end of line"
        let done = try Export.splice(output, into: bytes(file), name: "Q.md")
        #expect(done.bytes == bytes("above\n\(Export.begin)\none\ntwo\n\(Export.end)\nbelow, no end of line"))
        #expect(done.write == ExportWrite(added: 2, removed: 1))
        #expect(done.write.summary == "2 lines changed (2 added, 1 removed)")
    }

    @Test func aCRLFFileKeepsItsEndingsOutsideAndInside() throws {
        let file = "above\r\n\r\n\(Export.begin)\r\nold\r\n\(Export.end)\r\nbelow\r\n"
        let done = try Export.splice(output, into: bytes(file), name: "Q.md")
        #expect(done.bytes == bytes("above\r\n\r\n\(Export.begin)\r\none\r\ntwo\r\n\(Export.end)\r\nbelow\r\n"))
        #expect(try Export.splice(output, into: done.bytes, name: "Q.md").write.unchanged)
    }

    @Test func eachBrokenMarkerIsRefusedByName() {
        let pair = "\(Export.begin)\n\(Export.end)"
        #expect(refusal("nothing\n")?.contains("no begin marker") == true)
        #expect(refusal("\(Export.begin)\n")?.contains("no end marker") == true)
        #expect(refusal("\(Export.end)\n")?.contains("no begin marker") == true)
        #expect(refusal("\(Export.begin)\n\(pair)\n")?.contains("begin marker 2 times") == true)
        #expect(refusal("\(pair)\n\(Export.end)\n")?.contains("end marker 2 times") == true)
        #expect(refusal("\(Export.end)\n\(Export.begin)\n")?.contains("before the begin marker") == true)
        #expect(refusal("nothing\n")?.contains(pair) == true)
    }

    @Test func aMarkerInTheTextIsRefusedAndTheItemNamed() {
        let quoting = ExportOutput(lines: [.init(text: "    \(Export.end)", item: "H1.4")])
        #expect(refusal("\(Export.begin)\n\(Export.end)\n", quoting)?.contains("H1.4") == true)
    }

    private func file(_ text: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Q.md")
        try Data(text.utf8).write(to: url)
        return url
    }

    @Test func aMissingFileIsRefusedWithTheMarkersToAdd() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString).md")
        #expect(throws: StoreError.self) { try Export.write(output, from: Store(), into: url) }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aRefusalLeavesTheFileAlone() throws {
        let url = try file("nothing\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(throws: StoreError.self) { try Export.write(output, from: Store(), into: url) }
        #expect(try String(contentsOf: url, encoding: .utf8) == "nothing\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["Q.md"])
    }

    @Test func aChangeIsWrittenAndLeavesNoTempAndKeepsTheMode() throws {
        let url = try file("\(Export.begin)\n\(Export.end)\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
        #expect(try Export.write(output, from: Store(), into: url).added == 2)
        #expect(try String(contentsOf: url, encoding: .utf8) == "\(Export.begin)\none\ntwo\n\(Export.end)\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["Q.md"])
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o640)
    }

    @Test func aStoreThatDidNotFullyLoadIsRefusedAndNothingIsWritten() throws {
        let url = try file("\(Export.begin)\nold\n\(Export.end)\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        var partial = Store()
        partial.loadErrors = ["items/R/R2.1.md: this build does not know the field claimed_by; update Bocka"]
        #expect(throws: StoreError("read-only, a file did not load: items/R/R2.1.md: this build does not know the field claimed_by; update Bocka")) {
            try Export.write(output, from: partial, into: url)
        }
        #expect(try String(contentsOf: url, encoding: .utf8) == "\(Export.begin)\nold\n\(Export.end)\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["Q.md"])
    }

    @Test func unchangedContentWritesNothing() throws {
        let url = try file("\(Export.begin)\none\ntwo\n\(Export.end)\n")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let before = try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: url.path)
        #expect(try Export.write(output, from: Store(), into: url).summary == "unchanged")
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(after[.systemFileNumber] as? Int == before)
        #expect((after[.modificationDate] as? Date)?.timeIntervalSince1970 == 1_000_000)
    }
}
