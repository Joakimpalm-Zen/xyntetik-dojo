import Foundation

typealias Scalars = [Unicode.Scalar]

/// The plan's small vocabulary, read scalar by scalar so offsets stay exact and an emoji with a
/// variation selector is not one opaque character.
enum PlanLexer {
    static let markerWords: [(Unicode.Scalar, String)] = [("\u{1F464}", "owner"), ("\u{26D4}", "blocked"), ("\u{23F8}", "hold")]
    private static let variationSelector: Unicode.Scalar = "\u{FE0F}"

    /// GPU names with the shape of an ID. An archive can have them, and bare real IDs such as H10
    /// look no different, so they are listed by name.
    static let hardwareNames: Set<String> = ["H100", "H200"]

    static func isDigit(_ s: Unicode.Scalar) -> Bool { ("0"..."9").contains(s) }

    static func isWord(_ s: Unicode.Scalar) -> Bool {
        isDigit(s) || s == "_" || s.properties.isAlphabetic
    }

    static func isMarker(_ s: Unicode.Scalar) -> Bool { markerWords.contains { $0.0 == s } }

    /// The letters a plan's IDs start with: its projects, one to three capitals each. Nil reads any
    /// such letters, for a text whose plan is not at hand.
    typealias Letters = Set<String>?

    /// The end of the capitals an ID opens with: one to three of them.
    static func lettersEnd(_ s: Scalars, at: Int) -> Int {
        var i = at
        while i < s.count, i - at < 3, ("A"..."Z").contains(s[i]) { i += 1 }
        return i
    }

    /// The end of a plan ID at `at`, or nil: a project's letters, a number, dotted numbers, and at
    /// most one lowercase letter, ending at a non-word scalar.
    static func idEnd(_ s: Scalars, at: Int, letters: Letters) -> Int? {
        let end = lettersEnd(s, at: at)
        guard end > at else { return nil }
        if let letters, !letters.contains(string(s, at..<end)) { return nil }
        return shapeEnd(s, afterLetter: end)
    }

    /// An ID's shape under letters that are no project of the plan, such as Z9.1. Never an ID: only
    /// the importer's register looks for these, so what they hold does not go unmentioned.
    static func unknownIDEnd(_ s: Scalars, at: Int, letters: Set<String>) -> Int? {
        guard idEnd(s, at: at, letters: letters) == nil else { return nil }
        return idEnd(s, at: at, letters: nil)
    }

    /// Whether a line is a checkbox lead on such an ID.
    static func isUnknownDefinition(_ s: Scalars, letters: Set<String>) -> Bool {
        var i = 0
        while i < s.count, s[i] == " " { i += 1 }
        guard i + 5 < s.count, s[i] == "-", s[i + 1] == " ", s[i + 2] == "[", s[i + 4] == "]", s[i + 5] == " " else { return false }
        i += 6
        while i < s.count, s[i] == "*" { i += 1 }
        return unknownIDEnd(s, at: i, letters: letters) != nil
    }

    private static func shapeEnd(_ s: Scalars, afterLetter at: Int) -> Int? {
        var i = at
        guard i < s.count, isDigit(s[i]) else { return nil }
        while i < s.count, isDigit(s[i]) { i += 1 }
        while i + 1 < s.count, s[i] == ".", isDigit(s[i + 1]) {
            i += 1
            while i < s.count, isDigit(s[i]) { i += 1 }
        }
        if i < s.count, ("a"..."z").contains(s[i]) { i += 1 }
        if i < s.count, isWord(s[i]) { return nil }
        return i
    }

    static func string(_ s: Scalars, _ range: Range<Int>) -> String {
        var view = String.UnicodeScalarView()
        view.append(contentsOf: s[range])
        return String(view)
    }

    /// What opens a list line: `- [ ] 👤 **R5.5 Title`. Any part may be absent; the caller decides
    /// whether what is there makes a definition.
    struct Lead: Equatable {
        var indent: Int
        var bullet: Bool
        var box: Unicode.Scalar?
        var boxOffset: Int?
        var bold: Bool
        var idStart: Int
        var idEnd: Int

        var isDefinition: Bool { bullet || box != nil || bold }
    }

    static func checkbox(_ s: Scalars, at i: Int) -> Unicode.Scalar? {
        guard i + 3 < s.count, s[i] == "[", s[i + 2] == "]", s[i + 3] == " " else { return nil }
        let box = s[i + 1]
        return box == " " || box == "~" || box == "x" || box == "X" ? box : nil
    }

    /// Skips indent, bullet, checkbox and markers. Returns where the content starts.
    static func prefix(_ s: Scalars) -> (indent: Int, bullet: Bool, box: Unicode.Scalar?, boxOffset: Int?, content: Int) {
        var i = 0
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        let indent = i
        var bullet = false
        if i + 1 < s.count, s[i] == "-" || s[i] == "*" || s[i] == "+", s[i + 1] == " " {
            bullet = true
            i += 2
        }
        var box: Unicode.Scalar?
        var boxOffset: Int?
        if let found = checkbox(s, at: i) {
            box = found
            boxOffset = i
            i += 4
        }
        while i < s.count, isMarker(s[i]) {
            i += 1
            if i < s.count, s[i] == variationSelector { i += 1 }
            if i < s.count, s[i] == " " { i += 1 }
        }
        return (indent, bullet, box, boxOffset, i)
    }

    static func lead(_ s: Scalars, letters: Letters) -> Lead? {
        let p = prefix(s)
        var i = p.content
        var bold = false
        if i + 1 < s.count, s[i] == "*", s[i + 1] == "*" {
            bold = true
            i += 2
        }
        guard let end = idEnd(s, at: i, letters: letters) else { return nil }
        return Lead(indent: p.indent, bullet: p.bullet, box: p.box, boxOffset: p.boxOffset, bold: bold, idStart: i, idEnd: end)
    }

    /// `R7.16-R7.18` or `R1.3/R1.4` in a lead: a header over several IDs, not a definition of one.
    static func isRangeLead(_ s: Scalars, lead: Lead, letters: Letters) -> Bool {
        let i = lead.idEnd
        guard i + 1 < s.count, s[i] == "-" || s[i] == "/" else { return false }
        return s[i + 1] == "." || idEnd(s, at: i + 1, letters: letters) != nil
    }

    /// A checkbox lead with no ID after it: a task the plan never numbered.
    static func isUnnumberedCheckbox(_ s: Scalars, letters: Letters) -> Bool {
        prefix(s).box != nil && lead(s, letters: letters) == nil
    }

    struct Heading {
        var level: Int
        var text: Scalars
    }

    static func heading(_ s: Scalars) -> Heading? {
        var level = 0
        while level < s.count, s[level] == "#" { level += 1 }
        guard (1...6).contains(level), level < s.count, s[level] == " " else { return nil }
        return Heading(level: level, text: Array(s[(level + 1)...]))
    }

    struct InlineDefinition {
        var boxOffset: Int
        var box: Unicode.Scalar
        var bold: Bool
        var idStart: Int
        var idEnd: Int
    }

    /// Every `[ ] ID` in a span's text. The caller drops the one that is the span's own lead.
    static func inlineDefinitions(_ s: Scalars, letters: Letters) -> [InlineDefinition] {
        var found: [InlineDefinition] = []
        var i = 0
        while i < s.count {
            guard s[i] == "[", let box = checkbox(s, at: i) else {
                i += 1
                continue
            }
            var at = i + 4
            var bold = false
            if at + 1 < s.count, s[at] == "*", s[at + 1] == "*" {
                bold = true
                at += 2
            }
            if let end = idEnd(s, at: at, letters: letters) {
                found.append(InlineDefinition(boxOffset: i, box: box, bold: bold, idStart: at, idEnd: end))
                i = end
            } else {
                i += 1
            }
        }
        return found
    }

    struct Token: Equatable {
        var id: String
        var offset: Int
        var expanded: Bool
    }

    /// Every ID-shaped word in a text, known or not. `S11.9.9/.30` yields S11.9.9 and the expanded
    /// S11.9.30. `S12.1-.5` yields S12.1 and is reported, because the range is not enumerated.
    static func tokens(_ s: Scalars, letters: Letters) -> (tokens: [Token], elidedRanges: [(text: String, offset: Int)]) {
        var tokens: [Token] = []
        var ranges: [(String, Int)] = []
        var i = 0
        var lastEnd = -1
        while i < s.count {
            guard let end = idEnd(s, at: i, letters: letters), startsToken(s, at: i, lastEnd: lastEnd) else {
                i += 1
                continue
            }
            let id = string(s, i..<end)
            tokens.append(Token(id: id, offset: i, expanded: false))
            var j = end
            let stem = id.lastIndex(of: ".").map { String(id[..<$0]) }
            while let stem, j + 2 < s.count, s[j] == "/", s[j + 1] == ".", isDigit(s[j + 2]) {
                var k = j + 2
                while k < s.count, isDigit(s[k]) { k += 1 }
                if k < s.count, ("a"..."z").contains(s[k]) { k += 1 }
                tokens.append(Token(id: stem + string(s, (j + 1)..<k), offset: j + 1, expanded: true))
                j = k
            }
            if j + 2 < s.count, s[j] == "-", s[j + 1] == ".", isDigit(s[j + 2]) {
                var k = j + 2
                while k < s.count, isDigit(s[k]) { k += 1 }
                ranges.append((string(s, i..<k), i))
                j = k
            }
            lastEnd = j
            i = j
        }
        return (tokens, ranges)
    }

    /// `S12.1-.5` as S12.1 to S12.5. Anything else, or an unlikely span, yields nothing.
    static func expanded(range text: String) -> [String] {
        guard let dash = text.range(of: "-."), let dot = text[..<dash.lowerBound].lastIndex(of: ".") else { return [] }
        let stem = text[...dot]
        guard let first = Int(text[text.index(after: dot)..<dash.lowerBound]), let last = Int(text[dash.upperBound...]),
              first < last, last - first <= 200 else { return [] }
        return (first...last).map { "\(stem)\($0)" }
    }

    private static func startsToken(_ s: Scalars, at i: Int, lastEnd: Int) -> Bool {
        guard i > 0 else { return true }
        let before = s[i - 1]
        if before == "-" || before == "/" { return lastEnd == i - 1 }
        return !isWord(before) && before != "."
    }
}
