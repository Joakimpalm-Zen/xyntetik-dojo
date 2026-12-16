import Testing
@testable import BockaCore

@Suite struct FrontMatterTests {
    private func parse(_ text: String) throws -> (fields: [String: FrontMatter.Value], body: String) {
        try FrontMatter.parse(Array(text.utf8))
    }

    @Test func anItemRoundTripsByteForByte() throws {
        let item = Item(id: "X1.2", title: "[tag] A title: with a colon", kind: .category, project: "R", parent: "R1", rank: 20,
                        status: .partial, statusNote: "the rest", closed: "2026-01-02", size: "M-L", markers: ["owner", "hold"],
                        mentions: ["R2", "S3.1"], blockedBy: ["R9"], sameAs: ["R8"], related: ["R7"], runsOn: ["a-box"],
                        repos: ["x", "y"], definedIn: "R1.1", conflictsWith: "X1.1", sourceCommit: "abc", sourceSHA256: "def",
                        sourceLines: LineSpan(start: 3, end: 9),
                        hold: "why", ownerDecision: "which one?", ownerAction: "sign it", claimedBy: "lab-1", claimed: "2026-11-05",
                        body: "---\nnot front matter\n\n  - kept\n")
        let bytes = try item.rendered()
        let parsed = try FrontMatter.parse(bytes)
        let again = try Item(fields: parsed.fields, body: parsed.body)
        #expect(again == item)
        #expect(try again.rendered() == bytes)
    }

    @Test func aBracketedTitleStaysAScalar() throws {
        let parsed = try parse("---\ntitle: [not, a list]\n---\n")
        #expect(parsed.fields["title"] == .scalar("[not, a list]"))
    }

    @Test func anEmptyListAndEmptyBodyAreAllowed() throws {
        let parsed = try parse("---\nmentions: []\n---\n")
        #expect(parsed.fields["mentions"] == .list([]))
        #expect(parsed.body.isEmpty)
    }

    @Test func malformedFilesAreRefused() {
        #expect(throws: FrontMatterError.self) { try parse("id: R1\n---\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nid: R1\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nid: R1\nid: R2\n---\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nno colon here\n---\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nmentions: R1\n---\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nmentions: [R1,R2]\n---\n") }
        #expect(throws: FrontMatterError.self) { try parse("---\nTitle: x\n---\n") }
    }

    @Test func anUnknownFieldIsRefusedAndTheWaitingFieldsAreRead() throws {
        let base = "---\nid: R1\ntitle: t\nkind: segment\nproject: R\nparent: R\nrank: 10\nstatus: open\n"
        let unknown = try parse(base + "colour: red\n---\n")
        #expect(throws: FrontMatterError.self) { try Item(fields: unknown.fields, body: unknown.body) }
        let known = try parse(base + "hold: why\nowner_decision: which?\nowner_action: sign it\n---\n")
        let item = try Item(fields: known.fields, body: "")
        #expect(item.hold == "why")
        #expect(item.ownerDecision == "which?")
        #expect(item.ownerAction == "sign it")
    }

    @Test func aMultilineValueCannotBeWritten() {
        let item = Item(id: "R1", title: "two\nlines", kind: .segment, project: "R", rank: 10)
        #expect(throws: FrontMatterError.self) { try item.rendered() }
    }
}
