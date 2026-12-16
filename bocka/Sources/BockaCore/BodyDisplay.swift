import Foundation

/// One block of an item's text as the app shows it. The file keeps the plan's hard line breaks;
/// this joins them, so the text wraps at the pane width.
public struct BodyBlock: Equatable, Sendable {
    public enum Style: Equatable, Sendable {
        /// `picture` is a line that names a picture; `picture` below holds it, `text` its caption.
        case paragraph, heading, table, picture
    }

    public var style: Style
    public var indent: Int
    /// A bullet, number or checkbox glyph, shown in its own column.
    public var marker: String?
    public var text: String
    public var picture: Pictures.Line?

    public init(style: Style = .paragraph, indent: Int = 0, marker: String? = nil, text: String, picture: Pictures.Line? = nil) {
        self.style = style
        self.indent = indent
        self.marker = marker
        self.text = text
        self.picture = picture
    }
}

public enum BodyDisplay {
    public static func blocks(of item: Item) -> [BodyBlock] {
        blocks(in: withoutLead(item.body, imported: item.sourceLines != nil))
    }

    /// Drops what the title above already says: the heading, or the `- [ ] **ID Title**` lead. The
    /// lead is an import's: it opens with an ID of any project. A text written in Bocka has no lead,
    /// so with `imported` false its first line is kept whatever it names.
    public static func withoutLead(_ body: String, imported: Bool) -> String {
        let scalars = Array(body.unicodeScalars)
        let firstEnd = scalars.firstIndex(of: "\n") ?? scalars.count
        let first = Array(scalars[..<firstEnd])
        if PlanLexer.heading(first) != nil {
            return PlanLexer.string(scalars, min(firstEnd + 1, scalars.count)..<scalars.count)
        }
        guard imported, let lead = PlanLexer.lead(first, letters: nil), lead.isDefinition else { return body }
        var at = lead.idEnd
        func skipFiller() {
            while at < scalars.count, scalars[at] == " " || PlanLexer.isMarker(scalars[at]) || scalars[at] == "\u{FE0F}" { at += 1 }
        }
        func closingBold(from start: Int) -> Int? {
            var i = start
            while i + 1 < scalars.count {
                if scalars[i] == "*", scalars[i + 1] == "*" { return i }
                i += 1
            }
            return nil
        }
        if lead.bold, let close = closingBold(from: at) {
            at = close + 2
        } else {
            skipFiller()
            if at + 1 < scalars.count, scalars[at] == "*", scalars[at + 1] == "*", let close = closingBold(from: at + 2) {
                at = close + 2
            }
        }
        skipFiller()
        while at < scalars.count, ".:,;".unicodeScalars.contains(scalars[at]) { at += 1 }
        skipFiller()
        return PlanLexer.string(scalars, at..<scalars.count)
    }

    public static func blocks(in text: String) -> [BodyBlock] {
        var blocks: [BodyBlock] = []
        var open = false
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "---" {
                open = false
            } else if let picture = Pictures.line(trimmed) {
                blocks.append(BodyBlock(style: .picture, text: picture.caption, picture: picture))
                open = false
            } else if trimmed.hasPrefix("|") {
                blocks.append(BodyBlock(style: .table, text: trimmed))
                open = false
            } else if let heading = PlanLexer.heading(Array(trimmed.unicodeScalars)) {
                blocks.append(BodyBlock(style: .heading, text: PlanLexer.string(heading.text, 0..<heading.text.count)))
                open = false
            } else if let item = listItem(raw) {
                blocks.append(item)
                open = true
            } else if open {
                blocks[blocks.count - 1].text += " " + trimmed
            } else {
                blocks.append(BodyBlock(text: trimmed))
                open = true
            }
        }
        return blocks
    }

    private static func listItem(_ raw: Substring) -> BodyBlock? {
        let s = Array(raw.unicodeScalars)
        let p = PlanLexer.prefix(s)
        var at = p.indent
        var marker: String?
        if p.bullet {
            marker = "\u{2022}"
            at += 2
        } else {
            var end = at
            while end < s.count, PlanLexer.isDigit(s[end]) { end += 1 }
            if end > at, end + 1 < s.count, s[end] == ".", s[end + 1] == " " {
                marker = PlanLexer.string(s, at..<(end + 1))
                at = end + 2
            }
        }
        if let box = PlanLexer.checkbox(s, at: at) {
            marker = box == " " ? "\u{2610}" : box == "~" ? "\u{25D0}" : "\u{2611}"
            at += 4
        }
        guard let marker else { return nil }
        return BodyBlock(indent: p.indent / 2, marker: marker, text: PlanLexer.string(s, at..<s.count))
    }
}

/// Where a dragged card would land. The upper and lower edge of a card mean beside it; the middle
/// means under it.
public enum DropZone: Equatable, Sendable {
    case before, into, after

    public static func at(y: Double, height: Double) -> DropZone {
        if y < height * 0.3 { return .before }
        if y > height * 0.7 { return .after }
        return .into
    }
}

public struct DropPlan: Equatable, Sendable {
    public var parent: String
    public var position: Position

    /// The move a drop would make, or nil when the mutation layer would refuse it.
    public static func plan(_ store: Store, dragged: String, target: String, zone: DropZone) -> DropPlan? {
        guard dragged != target, let item = store.item(dragged), let over = store.item(target) else { return nil }
        let plan: DropPlan
        switch zone {
        case .into:
            plan = DropPlan(parent: target, position: .end)
        case .before, .after:
            guard let parent = over.parent else { return nil }
            plan = DropPlan(parent: parent, position: zone == .before ? .before(target) : .after(target))
        }
        if plan.parent == item.parent { return plan }
        return store.moveRefusal(dragged, parent: plan.parent) == nil ? plan : nil
    }
}
