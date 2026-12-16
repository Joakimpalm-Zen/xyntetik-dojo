import Foundation
import Testing

/// THE RULE for the Ubuntu window's stylesheet. The plan is shown in its own window and as a part of
/// another app's, and its stylesheet is given to the whole display. So:
///
/// 1. Every rule says whose widget it means: each selector STARTS at something that carries one of
///    the plan's own classes (`window.bocka`, `.bocka-part entry`, `button.bocka-quiet`,
///    `.bocka-tag.tag-held`). A rule that starts at a plain element (`scrollbar slider`) or at a class
///    without the name (`.tag-held`) styles the other app's widgets too.
/// 2. What is under the plan's own window has a twin under `.bocka-part`, the class the part carries
///    in another app's window: there is no `window.bocka` above it there.
/// 3. A widget in a popover sets its own margin. The system's theme gives every button under a header
///    bar a margin above and below; the plan's bar is a header bar in its own window and is not one
///    in another app's, and a popover belongs to the widget it opens from. Left to the theme, the
///    menu's rows stood twelve pixels further apart in the plan's own window than in the other.
///
/// This reads the stylesheet and fails on a rule that breaks 1, 2 or 3.
@Suite struct ThemeRulesTests {
    private struct Rule {
        var selectors: [String]
        var body: String
    }

    private func rules() throws -> [Rule] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/BockaGTK/LinuxTheme.swift"), encoding: .utf8)
        let start = try #require(source.range(of: "static let css = \"\"\""))
        let end = try #require(source.range(of: "\"\"\"", range: start.upperBound..<source.endIndex))
        var sheet = String(source[start.upperBound..<end.lowerBound])
        while let open = sheet.range(of: "/*"), let close = sheet.range(of: "*/", range: open.upperBound..<sheet.endIndex) {
            sheet.removeSubrange(open.lowerBound..<close.upperBound)
        }
        var found: [Rule] = []
        var rest = Substring(sheet)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            let head = rest[..<open].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = rest[rest.index(after: open)..<close].trimmingCharacters(in: .whitespacesAndNewlines)
            rest = rest[rest.index(after: close)...]
            // a line of the sheet that is not a rule for widgets (a colour's name)
            if head.hasPrefix("@") { continue }
            let selectors = head.split(separator: ",").map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            found.append(Rule(selectors: selectors, body: body))
        }
        return found
    }

    /// The part of a selector that names where it starts: up to the first space or `>`.
    private func start(of selector: String) -> String {
        String(selector.prefix { $0 != " " && $0 != ">" })
    }

    @Test func everyRuleStartsAtAWidgetOfThePlans() throws {
        let all = try rules()
        #expect(all.count > 80, "the stylesheet was not read: \(all.count) rules")
        let strays = all.flatMap(\.selectors).filter { !start(of: $0).contains(".bocka") }
        #expect(strays.isEmpty, """
        These rules do not start at a widget of the plan's, so they also style the app whose window the plan is \
        a part of. Start each at one of the plan's classes; see the rule at the top of this file.
        \(strays.joined(separator: "\n"))
        """)
    }

    @Test func whatIsUnderThePlansOwnWindowIsAlsoUnderItsPart() throws {
        // The window's own: its ground, and its header bar, which the part does not have.
        let onlyTheWindows = ["window.bocka", "window.bocka headerbar", "window.bocka headerbar:backdrop"]
        var missing: [String] = []
        for rule in try rules() {
            for selector in rule.selectors where selector.hasPrefix("window.bocka ") && !onlyTheWindows.contains(selector) {
                let twin = ".bocka-part " + selector.dropFirst("window.bocka ".count)
                if !rule.selectors.contains(twin) { missing.append("\(selector)   (wants \(twin) beside it)") }
            }
        }
        #expect(missing.isEmpty, """
        These rules hold in the plan's own window only: as a part of another app's window the same widgets \
        would look different. See the rule at the top of this file.
        \(missing.joined(separator: "\n"))
        """)
    }

    @Test func aRowOfAMenuSetsItsOwnMargin() throws {
        let row = try #require(try rules().first { $0.selectors == ["button.bocka-menu-item"] }, "the rule for a menu's row is gone")
        let sets = row.body.split(separator: ";").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("margin:") }
        #expect(sets, "a menu's row leaves its margin to the theme, which differs between the plan's own window and another app's")
    }
}
