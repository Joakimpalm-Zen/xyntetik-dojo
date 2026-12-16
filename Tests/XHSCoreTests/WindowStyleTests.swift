import Foundation
import Testing

/// THE RULE for the Ubuntu window's stylesheet. The stylesheet is given to the whole display, and the
/// window can hold a part that Dojo did not make. So every rule says which of Dojo's widgets it means:
///
/// 1. Each selector STARTS at something that carries one of Dojo's own classes (`window.dojo`,
///    `.dojo-tabs button`, `button.dojo-quiet`, `.dojo-state.state-idle`). A rule that starts at a class
///    without the name (`.state-idle`) or at a plain element styles whatever else carries it.
/// 2. From the window itself, `window.dojo`, a rule reaches down only to the window's own header bar.
///    `window.dojo entry` is every entry in the window, whoever made it. What Dojo makes carries a
///    class of its own for that: `entry.dojo-entry`, `checkbutton.dojo-check`. A new entry or check
///    box gets the class where it is made.
///
/// This reads the stylesheet in the window's source and fails on a rule that breaks 1 or 2.
@Suite struct WindowStyleTests {
    /// The text of the C string that starts after `from` and ends before `to`: its pieces joined, the
    /// lines of comment between them left out.
    private func string(in source: String, from: String, to: String) throws -> String {
        let start = try #require(source.range(of: from), "the window's source has no \(from)")
        let end = try #require(source.range(of: to, range: start.upperBound..<source.endIndex), "no \(to) after \(from)")
        var text = ""
        for line in source[start.upperBound..<end.lowerBound].split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("\"") else { continue }
            // the last piece has lost its closing mark to `to`
            var piece = trimmed.dropFirst()
            if let last = piece.lastIndex(of: "\""), piece[last...].count <= 2 { piece = piece[..<last] }
            text += piece.replacingOccurrences(of: "\\\"", with: "\"")
        }
        return text
    }

    private func selectors() throws -> [String] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/CDojoUI/dojo_ui.c"), encoding: .utf8)
        // the sheet itself, and the lines that lay the paper's flecks over it
        let sheet = try string(in: source, from: "static const char *STYLE =", to: "\";\n")
            + string(in: source, from: "char *style = g_strdup_printf(", to: ", full, thin);")
        var found: [String] = []
        var rest = Substring(sheet)
        while let open = rest.firstIndex(of: "{"), let close = rest[open...].firstIndex(of: "}") {
            for selector in rest[..<open].split(separator: ",") {
                found.append(selector.split(whereSeparator: \.isWhitespace).joined(separator: " "))
            }
            rest = rest[rest.index(after: close)...]
        }
        return found
    }

    @Test func everyRuleStartsAtAWidgetOfDojos() throws {
        let all = try selectors()
        #expect(all.count > 60, "the stylesheet was not read: \(all.count) selectors")
        let strays = all.filter { !String($0.prefix { $0 != " " && $0 != ">" }).contains(".dojo") }
        #expect(strays.isEmpty, """
        These rules do not start at a widget of Dojo's, so they style whatever else is in the window too. \
        Start each at one of Dojo's classes; see the rule at the top of this file.
        \(strays.joined(separator: "\n"))
        """)
    }

    @Test func fromTheWindowARuleReachesOnlyItsHeaderBar() throws {
        let reaching = try selectors().filter { $0.hasPrefix("window.dojo ") && !$0.hasPrefix("window.dojo headerbar") }
        #expect(reaching.isEmpty, """
        These rules name every such widget under the window, whoever made it. Give the widgets Dojo makes a \
        class of their own and name that; see the rule at the top of this file.
        \(reaching.joined(separator: "\n"))
        """)
    }
}
