import Foundation
import Testing
@testable import BockaCore

/// A command's JSON is written by Bocka's own writer. What a caller reads must be what the library's
/// writer gave: these parse both and compare the values.
@Suite struct JSONTextTests {
    /// The values a text parses to, in one fixed form, so two texts can be compared by what they say.
    private func values(_ data: Data) throws -> Data {
        try JSONSerialization.data(withJSONObject: try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]),
                                   options: [.sortedKeys, .fragmentsAllowed])
    }

    private func library(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed])
    }

    private func same(_ value: Any, _ what: String) throws {
        let ours = try JSONText.data(value)
        #expect(try values(ours) == values(try library(value)), "\(what): \(String(decoding: ours.prefix(300), as: UTF8.self))")
    }

    /// Every kind of text a body can hold.
    private var texts: [String] {
        var all = ["", " ", "plain", "a \"quoted\" word", "a back\\slash and \\\" both", "a/slash and </script>",
                   "two\nlines\r\nand a\ttab", "\u{08}\u{0C} the short ones", "\u{7F} delete, \u{80} and \u{9F}",
                   "åäö ÅÄÖ é ñ ü", "日本語のテキスト", "an emoji 🙂 and a flag 🇸🇪 and a family 👨‍👩‍👧",
                   "line\u{2028}separator and paragraph\u{2029}separator", "a zero\u{0}inside", "\u{FEFF}a mark first",
                   "combining e\u{301} and a\u{30A}", "{\"op\":\"claim\",\"time\":\"x\"}", "[1, 2, {\"a\": null}]",
                   "ends with a backslash \\", "\\u0041 written out", "tab\there", String(repeating: "long ", count: 5000)]
        // every control character on its own and between others
        for scalar in 0..<0x20 { all.append("a\(Character(UnicodeScalar(UInt8(scalar))))b") }
        return all
    }

    @Test func everyKindOfTextParsesToWhatTheLibraryWrote() throws {
        for text in texts { try same(text, "text") }
        try same(texts, "a list of them")
        try same(Dictionary(uniqueKeysWithValues: texts.enumerated().map { ("key \($0.offset) \($0.element.prefix(20))", $0.element) }), "as values and in keys")
    }

    @Test func numbersTruthValuesListsAndObjects() throws {
        for value in [0, 1, -1, 42, Int.max, Int.min, 1_000_000] as [Int] { try same(value, "\(value)") }
        try same(true, "true")
        try same(false, "false")
        try same([Any](), "an empty list")
        try same([String: Any](), "an empty object")
        try same([[String: Any]](), "an empty list of objects")
        let nested: [String: Any] = [
            "id": "R1.3", "rank": 30, "reviewed": true, "held": false, "body": "one\ntwo",
            "lists": ["blocked_by": ["R1.1", "R1.2"], "none": [String](), "numbers": [1, 2, 3], "mixed": ["a", 1, true, ["deep": ["deeper": [false]]]] as [Any]],
            "options": [["label": "yes", "why": "because"], ["label": "no"]],
            "lease": ["renewed": "2026-11-06T07:00:00Z", "ttl_seconds": 14400, "overdue_seconds": 12],
        ]
        try same(nested, "nested")
        // 1 and true stay what they are: a number is not written as a truth value, nor the other way
        #expect(String(decoding: try JSONText.data(["a": 1, "b": true, "c": 0, "d": false] as [String: Any]), as: UTF8.self)
            == #"{"a":1,"b":true,"c":0,"d":false}"#)
    }

    @Test func theBytesAreOfOneFixedForm() throws {
        // keys by their bytes, no spaces, a slash as it is, the short escapes by name
        let value: [String: Any] = ["b": "x/y", "a": ["t\tn\nq\"s\\"], "B": 2, "a_b": 1, "ab": 0, "å": "ö"]
        #expect(String(decoding: try JSONText.data(value), as: UTF8.self)
            == #"{"B":2,"a":["t\tn\nq\"s\\"],"a_b":1,"ab":0,"b":"x/y","å":"ö"}"#)
        #expect(String(decoding: try JSONText.data("\u{1}\u{1F}"), as: UTF8.self) == #""\u0001\u001f""#)
    }

    @Test func whatItDoesNotWriteItselfTheLibraryWrites() throws {
        // fractions, nothing, and the numbers the library's own reader gives back
        try same(1.5, "a fraction")
        try same(["half": 0.5, "nothing": NSNull(), "big": 1e21, "wide": Int64(7), "small": UInt8(3)] as [String: Any], "other kinds")
        let read = try JSONSerialization.jsonObject(with: Data(#"{"entries":[{"n":1,"t":true,"f":2.5,"s":"x","z":null,"l":[1,false]}]}"#.utf8))
        try same(read, "what the library read")
        try same(["command": "log", "entries": read, "schema_version": 1] as [String: Any], "inside our own")
        // and what cannot be JSON at all is still an error, not a wrong text
        // (asked of the library before it is given the value: on macOS it raises for such a value, and no Swift code catches that)
        #expect(throws: StoreError.self) { try JSONText.data(["when": Date()] as [String: Any]) }
        #expect(throws: StoreError.self) { try JSONText.data([1, [2, ["deep": Double.nan]]] as [Any]) }
        #expect(throws: StoreError.self) { try JSONText.data(Double.infinity) }
        #expect(throws: StoreError.self) { try JSONText.data(["a": ["b": URL(fileURLWithPath: "/tmp")]] as [String: Any]) }
    }

    @Test func theSamplePlansItemsAndNotes() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = [UInt8](try Data(contentsOf: root.appendingPathComponent("sample/plan.md")))
        let store = try Importer.run(source: source, commit: "test")
        #expect(store.items.count > 20 && !store.notes.isEmpty)
        let items: [[String: Any]] = store.items.map { item in
            var d: [String: Any] = ["id": item.id, "title": item.title, "body": item.body, "rank": item.rank, "reviewed": item.reviewed,
                                    "markers": item.markers, "mentions": item.mentions, "blocked_by": item.blockedBy, "repos": item.repos]
            d["parent"] = item.parent
            d["status_note"] = item.statusNote
            return d
        }
        let notes: [[String: Any]] = store.notes.map { ["name": $0.name, "number": $0.number, "title": $0.title, "body": $0.body] }
        try same(["command": "list", "items": items, "notes": notes, "schema_version": 1] as [String: Any], "the sample plan")
    }

    @Test func aBodyWithoutAPictureLineIsToldFromItsBytes() {
        #expect(Pictures.lines(in: "").isEmpty)
        #expect(Pictures.lines(in: "No picture here.\nAn exclamation! And [a bracket].\n! [apart](R1.3/a.png)").isEmpty)
        #expect(Pictures.lines(in: "Text.\n![a caption](R1.3/shot.png)\nMore.").map(\.text) == ["![a caption](R1.3/shot.png)"])
        #expect(Pictures.lines(in: "![one](R1.3/a.png)\n  ![two](R1.4/b.jpg)  \nin a line ![not one](R1.3/c.png) no").map(\.file) == ["a.png", "b.jpg"])
        #expect(Pictures.lines(in: "å![ä](R1.3/ö.png)").isEmpty)
        #expect(Pictures.lines(in: "![ä](R1.3/shot.png)").map(\.caption) == ["ä"])
    }
}
