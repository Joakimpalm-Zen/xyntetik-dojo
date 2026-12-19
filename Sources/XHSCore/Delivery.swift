import Foundation

/// How a relayed message becomes keystrokes.
public enum Delivery {
    public static let enter: [UInt8] = [13]
    static let pasteStart: [UInt8] = Array("\u{1b}[200~".utf8)
    static let pasteEnd: [UInt8] = Array("\u{1b}[201~".utf8)

    /// Unicode tags can carry a second, invisible string. Filter the tag block
    /// on both sends and screen reads before any text is delivered or recorded.
    static func withoutUnicodeTags(_ text: String) -> String {
        // All tag scalars start with F3 in UTF-8. Avoid copying ordinary screen reads.
        guard text.utf8.contains(0xF3) else { return text }
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { !(0xE0000...0xE007F).contains($0.value) }))
    }

    /// Removes everything that could act as a terminal control: ESC, other C0 and C1 controls and DEL.
    /// Keeps line breaks (normalised to \n); tabs become spaces. Trims surrounding whitespace.
    /// The characters that turn the reading direction around (embeddings, overrides and isolates) go too:
    /// with one, text can show in another order than it was sent in (D35.3).
    public static func sanitize(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        let normalised = withoutUnicodeTags(text).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for s in normalised.unicodeScalars {
            switch s.value {
            case 0x0A, 0x85, 0x2028, 0x2029: out.append("\n")   // line feed, next line, line and paragraph separators
            case 0x09: out.append(" ")
            case 0x00...0x1F, 0x7F...0x9F: continue             // the other C0 and C1 controls
            case 0x202A...0x202E, 0x2066...0x2069: continue     // direction embeddings, overrides and isolates
            default: out.append(s)
            }
        }
        return String(out).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The message as it appears in the target terminal. A harness that puts its own `[from: ...]` tag
    /// at the front of its text loses it: the tag is the bus's, from the token, never from the text.
    public static func line(from sender: String, text: String) -> String {
        // A later line of the text that starts like a tag would read as another sender's message: it is
        // set in by one space, so only the bus writes a line that begins with [from:.
        let body = stripLeadingTags(text).split(separator: "\n", omittingEmptySubsequences: false)
            .enumerated().map { i, line in i > 0 ? setIn(line) : String(line) }
            .joined(separator: "\n")
        return "[from: \(sender)] \(body)"
    }

    static let tagStart = "[from:"
    private static let rtl = try! NSRegularExpression(pattern: #"[\p{bc=R}\p{bc=AL}]"#)

    /// A later line as the bus types it: one that could show as beginning with a tag is set in by one space
    /// (D35.3). What a terminal does with a character that is not plain ASCII at the start of a line, or
    /// inside the tag, cannot be known from here: it may draw it into the cell before, give it no column, or
    /// drop it. So the test asks nothing about widths. It reads the line's start without every character
    /// that is not printable ASCII, and if what is left begins with a tag the line is set in. Anything
    /// invisible, combining, dropped or zero-width, before the tag or inside it, ends in an indent. The
    /// cost is one space a line did not strictly need, for one like "é[from: x]". The characters stay where
    /// they were: the indent is the protection. A line that begins with a plain space is set in already.
    /// If a tag follows right-to-left text, indentation can move to the right of
    /// the row. A visible Latin word anchors that line even in terminals that drop
    /// direction marks. Leave ordinary right-to-left text alone.
    static func setIn(_ line: Substring) -> String {
        if line.utf8.contains(0x5B), line.utf8.contains(where: { $0 >= 128 }),
           rtl.firstMatch(in: String(line), range: NSRange(location: 0, length: line.utf16.count)) != nil {
            let ascii = line.unicodeScalars.filter { (0x20...0x7E).contains($0.value) }
            if String(ascii).contains(tagStart) { return "text: " + line }
        }
        var start = ""
        for scalar in line.unicodeScalars where scalar.value >= 0x20 && scalar.value <= 0x7E {
            start.unicodeScalars.append(scalar)
            if start.unicodeScalars.count == tagStart.unicodeScalars.count { break }
        }
        return start == tagStart ? " " + line : String(line)
    }

    static func stripLeadingTags(_ text: String) -> String {
        var t = Substring(text)
        while t.hasPrefix("[from: "), let close = t.firstIndex(of: "]"), !t[t.index(t.startIndex, offsetBy: 7)..<close].contains("[") {
            t = t[t.index(after: close)...].drop(while: { $0 == " " })
        }
        return String(t)
    }

    /// What a drop of files or folders from the Finder types into a pane: each path quoted for the shell
    /// where it needs it, one space between paths and one after the last, as Terminal.app types them.
    public static func droppedPaths(_ paths: [String]) -> String {
        paths.map { Shell.quote($0) + " " }.joined()
    }

    /// The keystrokes for a message, without the final Enter.
    /// With bracketed paste on, a multi-line message arrives as one paste; without it, line breaks become spaces.
    public static func bytes(_ message: String, bracketedPaste: Bool) -> [UInt8] {
        if bracketedPaste {
            return pasteStart + Array(message.utf8) + pasteEnd
        }
        return Array(message.replacingOccurrences(of: "\n", with: " ").utf8)
    }
}
