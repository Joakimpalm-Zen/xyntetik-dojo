#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

/// One thing the importer decided or could not classify. Sorted by category in the report.
public struct Ambiguity: Equatable, Sendable {
    public enum Category: String, CaseIterable, Sendable {
        case conflict = "ID defined twice"
        case ambiguousMention = "Mention of a colliding ID"
        case groupHeader = "Range lead kept as a note"
        case missingIntermediate = "Dotted parent not defined in the plan"
        case position = "Dotted ID and physical position disagree"
        case inlineDefinition = "Defined inside another item's span"
        case unusualKind = "Kind skips a level of the staircase"
        case letterSuffix = "ID with a letter suffix"
        case noCheckbox = "Definition with no checkbox"
        case doneUnderOpen = "Status of child and parent disagree"
        case unnumberedCheckbox = "Checkbox with no ID"
        case trailingProse = "Column-zero text absorbed by a list item"
        case markerOffLead = "Marker away from the lead line"
        case sizeUnclear = "Size-like text not taken as the size"
        case droppedToken = "ID-shaped word dropped from mentions"
        case elidedRange = "Elided range not enumerated"
        case statedSameAs = "same_as stated in the plan"
        case unknownProject = "Heading with an unknown project letter, kept as a note"
    }

    public var category: Category
    public var line: Int?
    public var id: String?
    public var detail: String
}

public struct ImportResult {
    public var items: [Item]
    public var notes: [Note]
    public var ambiguities: [Ambiguity]
    public var sourceSHA256: String
    public var sourceBytes: Int
    public var sourceLines: Int
    public var commit: String
    public var expandedMentions: Int
    public var truncatedTitles: Int
    public var retired = RetiredIDs()
    /// What the archive scan named and left out of the retired list.
    public var retiredScan = ArchiveScan()
}

/// One file of the archive, by its path relative to the archive directory.
public struct ArchiveFile: Sendable {
    public var name: String
    public var bytes: [UInt8]

    public init(name: String, bytes: [UInt8]) {
        self.name = name
        self.bytes = bytes
    }

    /// Every Markdown file under a directory, sorted. Read-only. A file with the same bytes as
    /// `source` is left out: when the plan being imported sits in its own archive, it would otherwise
    /// count as the archive naming its IDs. Older snapshots of the plan stay in, because they are the
    /// only record of some retired IDs.
    public static func read(_ dir: URL, excluding source: [UInt8]? = nil) throws -> [ArchiveFile] {
        guard let walker = FileManager.default.enumerator(atPath: dir.path) else {
            throw FrontMatterError("cannot read the archive at \(dir.path)")
        }
        var files: [ArchiveFile] = []
        for case let path as String in walker where path.hasSuffix(".md") {
            files.append(ArchiveFile(name: path, bytes: [UInt8](try Data(contentsOf: dir.appendingPathComponent(path)))))
        }
        guard !files.isEmpty else { throw FrontMatterError("no Markdown files in the archive at \(dir.path)") }
        return files.filter { $0.bytes != source }.sorted { $0.name < $1.name }
    }
}

public struct ArchiveScan: Equatable, Sendable {
    public var files = 0
    /// IDs the archive names that the plan still defines: live, not retired.
    public var liveIDs = 0
    /// Words the archive has that are hardware names, with the files they are in.
    public var hardwareNames: [String: [String]] = [:]
}

public enum Importer {
    private struct Line {
        var number: Int
        var text: String
        var scalars: Scalars
    }

    private enum Opener {
        case note(title: String, level: Int?, groupIndent: Int?)
        case definition(id: String, lead: PlanLexer.Lead?, title: String?)
    }

    private struct Span {
        var opener: Opener
        var lines: ArraySlice<Line>
        var start: Int { lines.first!.number }
        var end: Int { lines.last!.number }
    }

    private struct Draft {
        var id: String
        var bareID: String
        var title: String
        var box: Unicode.Scalar?
        var isHeading: Bool
        var lines: LineSpan
        var ownText: Scalars
        var size: String?
        var markers: [String]
        var mentions: [String]
        var definedIn: String?
        var conflictsWith: String?
        var physical: String?
        var section: String
        var body: String
        var statedSameAs: String?
    }

    public static func run(source: [UInt8], commit: String, archive: [ArchiveFile] = []) throws -> ImportResult {
        let text = String(decoding: source, as: UTF8.self)
        guard Array(text.utf8) == source else { throw FrontMatterError("the source is not valid UTF-8") }
        let lines = splitLines(source)
        let projects = projects(in: lines.map(\.scalars))
        let letters = Set(projects.map(\.id))
        let spans = findSpans(lines, letters: letters)
        let sha = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        var walker = Walker(lines: lines, spans: spans, commit: commit, sha: sha, projects: projects, letters: letters)
        walker.collectDefinitions()
        walker.scanArchive(archive)
        walker.walk()
        return walker.finish(sourceBytes: source.count)
    }

    private static func splitLines(_ source: [UInt8]) -> [Line] {
        var lines: [Line] = []
        var at = 0
        while at < source.count {
            let newline = source[at...].firstIndex(of: 0x0A)
            let next = newline.map { $0 + 1 } ?? source.count
            var contentEnd = newline ?? source.count
            if contentEnd > at, source[contentEnd - 1] == 0x0D { contentEnd -= 1 }
            lines.append(Line(
                number: lines.count + 1,
                text: String(decoding: source[at..<next], as: UTF8.self),
                scalars: Array(String(decoding: source[at..<contentEnd], as: UTF8.self).unicodeScalars)
            ))
            at = next
        }
        return lines
    }

    /// The heading a plan lists its projects under.
    static let projectsHeading = "Projects"

    /// The plan's projects, in its order: letters and titles. A plan says them in a list under a
    /// heading named Projects, one line each, `- W: Website`. A plan with no such list has the
    /// projects its segment headings name (`## W1 - Title`), each titled with its letters.
    static func projects(in lines: [Scalars]) -> [(id: String, title: String)] {
        var listed: [(id: String, title: String)] = []
        var named: [(id: String, title: String)] = []
        var inList = false
        for s in lines {
            if let heading = PlanLexer.heading(s) {
                let text = PlanLexer.string(heading.text, 0..<heading.text.count).trimmingCharacters(in: .whitespaces)
                inList = text == projectsHeading
                if heading.level >= 2, let end = PlanLexer.idEnd(heading.text, at: 0, letters: nil), isSegmentHeading(heading.text, idEnd: end) {
                    let letters = PlanLexer.string(heading.text, 0..<PlanLexer.lettersEnd(heading.text, at: 0))
                    if !named.contains(where: { $0.id == letters }) { named.append((letters, letters)) }
                }
            } else if inList, let entry = projectLine(s), !listed.contains(where: { $0.id == entry.id }) {
                listed.append(entry)
            }
        }
        return listed.isEmpty ? named : listed
    }

    /// `- W: Website`: a bullet, one to three capitals, a colon and the title.
    private static func projectLine(_ s: Scalars) -> (id: String, title: String)? {
        let p = PlanLexer.prefix(s)
        guard p.bullet, p.box == nil else { return nil }
        let end = PlanLexer.lettersEnd(s, at: p.content)
        guard end > p.content, end + 1 < s.count, s[end] == ":", s[end + 1] == " " else { return nil }
        let title = PlanLexer.string(s, (end + 2)..<s.count).trimmingCharacters(in: .whitespaces)
        return title.isEmpty ? nil : (PlanLexer.string(s, p.content..<end), title)
    }

    /// A heading that is an ID alone or an ID, ` - ` and a title.
    private static func isSegmentHeading(_ t: Scalars, idEnd end: Int) -> Bool {
        end == t.count || (end + 3 <= t.count && Array(t[end..<(end + 3)]) == [" ", "-", " "])
    }

    private static func findSpans(_ lines: [Line], letters: Set<String>) -> [Span] {
        var starts: [(index: Int, opener: Opener)] = []
        for (index, line) in lines.enumerated() {
            if let opener = opener(for: line.scalars, letters: letters) {
                starts.append((index, opener))
            } else if index == 0 {
                starts.append((0, .note(title: "Preamble", level: nil, groupIndent: nil)))
            }
        }
        return starts.enumerated().map { n, start in
            let end = n + 1 < starts.count ? starts[n + 1].index : lines.count
            return Span(opener: start.opener, lines: lines[start.index..<end])
        }
    }

    /// A heading in the shape of a segment, `Z9` or `Z9 - Title`, under letters that are no project.
    static func namesUnknownProject(_ title: String, letters: Set<String>) -> Bool {
        let scalars = Array(title.unicodeScalars)
        guard let end = PlanLexer.unknownIDEnd(scalars, at: 0, letters: letters) else { return false }
        return isSegmentHeading(scalars, idEnd: end)
    }

    private static func opener(for s: Scalars, letters: Set<String>) -> Opener? {
        if let heading = PlanLexer.heading(s) {
            let t = heading.text
            if heading.level >= 2, let end = PlanLexer.idEnd(t, at: 0, letters: letters) {
                let dash: Scalars = [" ", "-", " "]
                if end == t.count {
                    return .definition(id: PlanLexer.string(t, 0..<end), lead: nil, title: PlanLexer.string(t, 0..<end))
                }
                if end + 3 <= t.count, Array(t[end..<(end + 3)]) == dash {
                    return .definition(id: PlanLexer.string(t, 0..<end), lead: nil, title: PlanLexer.string(t, (end + 3)..<t.count))
                }
            }
            return .note(title: PlanLexer.string(t, 0..<t.count), level: heading.level, groupIndent: nil)
        }
        guard let lead = PlanLexer.lead(s, letters: letters), lead.isDefinition else { return nil }
        if PlanLexer.isRangeLead(s, lead: lead, letters: letters) {
            return .note(title: "", level: nil, groupIndent: lead.indent)
        }
        return .definition(id: PlanLexer.string(s, lead.idStart..<lead.idEnd), lead: lead, title: nil)
    }

    private struct Walker {
        let lines: [Line]
        let spans: [Span]
        let commit: String
        let sha: String
        let projects: [(id: String, title: String)]
        let letters: Set<String>

        var drafts: [Draft] = []
        var notes: [Note] = []
        var ambiguities: [Ambiguity] = []
        var holders: Set<String> = []
        var knownSegments: Set<String> = []
        var definedIDs: Set<String> = []
        var retired = RetiredIDs()
        var archiveScan = ArchiveScan()
        var expandedMentions = 0
        var truncatedTitles = 0

        // The physical position, tracked separately from the dotted ID so the two can be compared.
        var segment: String?
        var section = "the top of the plan"
        var stack: [(indent: Int, id: String?)] = []

        init(lines: [Line], spans: [Span], commit: String, sha: String, projects: [(id: String, title: String)], letters: Set<String>) {
            self.lines = lines
            self.spans = spans
            self.commit = commit
            self.sha = sha
            self.projects = projects
            self.letters = letters
        }

        /// A word inside a packed paragraph is read for both the holder and the child: one entry.
        mutating func note(_ category: Ambiguity.Category, line: Int?, id: String?, _ detail: String) {
            let entry = Ambiguity(category: category, line: line, id: id, detail: detail)
            if !ambiguities.contains(entry) { ambiguities.append(entry) }
        }

        /// A segment is live when the plan defines an ID in it or names one of its IDs in dotted
        /// form anywhere. A bare word such as H100 proves nothing by itself.
        mutating func collectDefinitions() {
            for span in spans {
                if case .definition(let id, _, _) = span.opener {
                    definedIDs.insert(id)
                    knownSegments.insert(Walker.segmentOf(id))
                }
                let text = Array(span.lines.map(\.text).joined().unicodeScalars)
                for token in PlanLexer.tokens(text, letters: letters).tokens {
                    if token.id.contains(".") { knownSegments.insert(Walker.segmentOf(token.id)) }
                }
                for inline in PlanLexer.inlineDefinitions(text, letters: letters) {
                    let id = PlanLexer.string(text, inline.idStart..<inline.idEnd)
                    definedIDs.insert(id)
                    knownSegments.insert(Walker.segmentOf(id))
                }
            }
        }

        /// Retired means named by the archive and not defined in the plan. The archive also names
        /// most live IDs, and it has hardware names in the same letter and number shape.
        mutating func scanArchive(_ archive: [ArchiveFile]) {
            archiveScan.files = archive.count
            var named: [String: [String]] = [:]
            for file in archive {
                let text = Array(String(decoding: file.bytes, as: UTF8.self).unicodeScalars)
                let found = PlanLexer.tokens(text, letters: letters)
                var ids = Set(found.tokens.map(\.id))
                for range in found.elidedRanges { ids.formUnion(PlanLexer.expanded(range: range.text)) }
                for id in ids {
                    if PlanLexer.hardwareNames.contains(Walker.segmentOf(id)) {
                        archiveScan.hardwareNames[id, default: []].append(file.name)
                    } else {
                        named[id, default: []].append(file.name)
                    }
                }
            }
            archiveScan.liveIDs = named.keys.filter { definedIDs.contains($0) }.count
            retired.files = named.filter { !definedIDs.contains($0.key) }
        }

        static func segmentOf(_ id: String) -> String {
            let head = id.split(separator: ".").first.map(String.init) ?? id
            return head.last?.isLowercase == true ? String(head.dropLast()) : head
        }

        mutating func walk() {
            let noteCount = spans.filter { if case .note = $0.opener { return true } else { return false } }.count
            let width = max(2, String(noteCount).count)
            var noteNumber = 0
            for span in spans {
                switch span.opener {
                case .note(let title, let level, let groupIndent):
                    noteNumber += 1
                    walkNote(span, title: title, level: level, groupIndent: groupIndent, number: noteNumber, width: width)
                case .definition(let id, let lead, let title):
                    walkDefinition(span, bareID: id, lead: lead, headingTitle: title)
                }
            }
        }

        private mutating func walkNote(_ span: Span, title: String, level: Int?, groupIndent: Int?, number: Int, width: Int) {
            var title = title
            if let groupIndent {
                let first = span.lines.first!.scalars
                let lead = PlanLexer.lead(first, letters: letters)!
                let joined = joinedScalars(span)
                let derived = Importer.deriveTitle(after: Array(joined[lead.idStart...]), boldLead: lead.bold)
                title = derived.title
                pop(to: groupIndent)
                stack.append((groupIndent, nil))
                note(.groupHeader, line: span.start, id: nil, "\"\(title)\" names a range, not one ID. Kept as a note; the items under it take their parent from their dotted IDs.")
            } else if let level {
                stack = []
                if level <= 2 {
                    segment = nil
                    section = title
                }
                if Importer.namesUnknownProject(title, letters: letters) {
                    let count = definitionsUnder(heading: span.start, level: level)
                    note(.unknownProject, line: span.start, id: nil, "\"\(title)\" names no project this importer knows. Kept as a note, with \(count) item \(count == 1 ? "definition" : "definitions") under it left out of the outline.")
                }
            }
            let name = String(format: "%0\(width)d", number) + "-" + Importer.slug(title)
            notes.append(Note(name: name, title: title, sourceCommit: commit, sourceSHA256: sha,
                              sourceLines: LineSpan(start: span.start, end: span.end), body: bodyText(span)))
            let text = joinedScalars(span)
            let ownBox = groupIndent != nil ? PlanLexer.lead(span.lines.first!.scalars, letters: letters)?.boxOffset : nil
            addInlineDefinitions(in: text, span: span, holder: name, ownerLeadBox: ownBox)
        }

        /// Items written under a heading with an unknown letter, down to the next heading at its level
        /// or above. Deeper headings are its own, so what sits under them counts too.
        private func definitionsUnder(heading line: Int, level: Int) -> Int {
            var count = 0
            for next in lines.dropFirst(line) {
                if let heading = PlanLexer.heading(next.scalars), heading.level <= level { break }
                if PlanLexer.isUnknownDefinition(next.scalars, letters: letters) { count += 1 }
            }
            return count
        }

        private mutating func walkDefinition(_ span: Span, bareID: String, lead: PlanLexer.Lead?, headingTitle: String?) {
            let text = joinedScalars(span)
            let isHeading = lead == nil
            var physical: String?
            if isHeading {
                segment = bareID
                section = "segment \(bareID)"
                stack = []
            } else {
                pop(to: lead!.indent)
                physical = stack.last(where: { $0.id != nil })?.id ?? segment
            }
            let id = claim(bareID, line: span.start, title: headingTitle)
            if let lead { stack.append((lead.indent, id.final)) }

            let inline = PlanLexer.inlineDefinitions(text, letters: letters).filter { $0.boxOffset != lead?.boxOffset }
            let ownEnd = inline.first?.boxOffset ?? text.count
            let idEnd = lead?.idEnd ?? 0
            let own = Array(text[min(idEnd, ownEnd)..<ownEnd])

            var title = headingTitle ?? ""
            if !isHeading {
                let derived = Importer.deriveTitle(after: own, boldLead: lead!.bold)
                title = derived.title.isEmpty ? bareID : derived.title
                if derived.truncated { truncatedTitles += 1 }
            }
            let sizeScope = isHeading ? Array(span.lines.first!.scalars) : own
            let size = readSize(sizeScope, id: id.final, line: span.start)
            let masked = inline.map { $0.idStart }
            drafts.append(Draft(
                id: id.final, bareID: bareID, title: title, box: lead?.box, isHeading: isHeading,
                lines: LineSpan(start: span.start, end: span.end), ownText: own, size: size,
                markers: markers(in: Array(text[..<ownEnd]), span: span, id: id.final),
                mentions: mentions(in: text, self: bareID, masked: Set(masked + (lead.map { [$0.idStart] } ?? [])), firstLine: span.start),
                definedIn: nil, conflictsWith: id.holder, physical: physical, section: section, body: bodyText(span),
                statedSameAs: Importer.statedSameAs(in: own, letters: letters)
            ))
            noteProse(span, id: id.final, isListLead: !isHeading)
            addInlineDefinitions(in: text, span: span, holder: id.final, ownerLeadBox: lead?.boxOffset)
        }

        private mutating func addInlineDefinitions(in text: Scalars, span: Span, holder: String, ownerLeadBox: Int?) {
            let inline = PlanLexer.inlineDefinitions(text, letters: letters).filter { $0.boxOffset != ownerLeadBox }
            for (n, def) in inline.enumerated() {
                let bare = PlanLexer.string(text, def.idStart..<def.idEnd)
                let sliceEnd = n + 1 < inline.count ? inline[n + 1].boxOffset : text.count
                let startLine = lineNumber(text, offset: def.boxOffset, firstLine: span.start)
                let endLine = lineNumber(text, offset: max(def.boxOffset, sliceEnd - 1), firstLine: span.start)
                let id = claim(bare, line: startLine, title: nil)
                let own = Array(text[def.idEnd..<sliceEnd])
                let derived = Importer.deriveTitle(after: own, boldLead: def.bold)
                if derived.truncated { truncatedTitles += 1 }
                let slice = Array(text[def.boxOffset..<sliceEnd])
                drafts.append(Draft(
                    id: id.final, bareID: bare, title: derived.title.isEmpty ? bare : derived.title, box: def.box, isHeading: false,
                    lines: LineSpan(start: startLine, end: endLine), ownText: own,
                    size: readSize(own, id: id.final, line: startLine),
                    markers: Importer.markerWords(in: own),
                    mentions: mentions(in: slice, self: bare, masked: [def.idStart - def.boxOffset], firstLine: startLine),
                    definedIn: holder, conflictsWith: id.holder, physical: holder, section: section, body: "",
                    statedSameAs: Importer.statedSameAs(in: own, letters: letters)
                ))
            }
        }

        /// The first definition keeps the ID. A later one is real work with a key no plan ID can have.
        private mutating func claim(_ bare: String, line: Int, title: String?) -> (final: String, holder: String?) {
            if holders.insert(bare).inserted { return (bare, nil) }
            let key = "\(bare)~L\(line)"
            note(.conflict, line: line, id: key, "\(bare) is already defined. Imported under the provisional key \(key) with conflicts_with: \(bare). Needs a human to assign an ID in the source plan.")
            return (key, bare)
        }

        private mutating func pop(to indent: Int) {
            while let last = stack.last, last.indent >= indent { stack.removeLast() }
        }

        private func joinedScalars(_ span: Span) -> Scalars {
            Array(bodyText(span).unicodeScalars)
        }

        private func bodyText(_ span: Span) -> String {
            span.lines.map(\.text).joined()
        }

        private func lineNumber(_ text: Scalars, offset: Int, firstLine: Int) -> Int {
            firstLine + text[..<min(offset, text.count)].lazy.filter { $0 == "\n" }.count
        }

        private mutating func readSize(_ own: Scalars, id: String, line: Int) -> String? {
            let found = Importer.readSize(in: PlanLexer.string(own, 0..<min(own.count, Importer.sizeWindow)))
            if let unclear = found.unclear {
                note(.sizeUnclear, line: line, id: id, "\"(\(unclear))\" has a size in it but not as the item's own size; no size set.")
            }
            return found.size
        }

        /// `text` starts at the span's first scalar, because a marker often stands before the ID.
        private mutating func markers(in text: Scalars, span: Span, id: String) -> [String] {
            let words = Importer.markerWords(in: text)
            let lead = span.lines.first!.scalars
            for (scalar, word) in PlanLexer.markerWords where text.contains(scalar) && !lead.contains(scalar) {
                note(.markerOffLead, line: span.start, id: id, "\(word) marker in the text, not on the lead line; kept as a marker.")
            }
            return words
        }

        private mutating func mentions(in text: Scalars, self bare: String, masked: Set<Int>, firstLine: Int) -> [String] {
            let found = PlanLexer.tokens(text, letters: letters)
            var result: [String] = []
            for token in found.tokens where !masked.contains(token.offset) && token.id != bare {
                if !knownSegments.contains(Walker.segmentOf(token.id)), !retired.contains(token.id) {
                    note(.droppedToken, line: lineNumber(text, offset: token.offset, firstLine: firstLine), id: nil,
                         "\(token.id): segment \(Walker.segmentOf(token.id)) is not live in this plan and the word is not in the retired list.")
                    continue
                }
                if !result.contains(token.id) {
                    result.append(token.id)
                    if token.expanded { expandedMentions += 1 }
                }
            }
            for range in found.elidedRanges {
                note(.elidedRange, line: lineNumber(text, offset: range.offset, firstLine: firstLine), id: nil,
                     "\(range.text): only the first ID is a mention; the range is not enumerated.")
            }
            return result
        }

        private mutating func noteProse(_ span: Span, id: String, isListLead: Bool) {
            let lines = Array(span.lines)
            for (n, line) in lines.enumerated() {
                if PlanLexer.isUnnumberedCheckbox(line.scalars, letters: letters) {
                    note(.unnumberedCheckbox, line: line.number, id: id,
                         "\"\(preview(line.scalars))\" stays in the body of \(id); it has no ID to file it under.")
                }
                guard isListLead, n > 0, lines[n - 1].scalars.isEmpty, let first = line.scalars.first else { continue }
                if first != " ", first != "\t", PlanLexer.prefix(line.scalars).bullet == false {
                    note(.trailingProse, line: line.number, id: id, "\"\(preview(line.scalars))\" follows a blank line at column zero but stays in this item's span: no heading or definition ends the item.")
                }
            }
        }

        private func preview(_ s: Scalars) -> String {
            let text = PlanLexer.string(s, 0..<min(s.count, 70)).trimmingCharacters(in: .whitespaces)
            return s.count > 70 ? text + "..." : text
        }

        // MARK: After every span is read

        mutating func finish(sourceBytes: Int) -> ImportResult {
            var items: [Item] = []
            var nextRank: [String: Int] = [:]
            func rank(under parent: String) -> Int {
                nextRank[parent, default: 0] += 10
                return nextRank[parent]!
            }
            for project in projects {
                items.append(Item(id: project.id, title: project.title, kind: .project, project: project.id,
                                  rank: rank(under: ""), sourceCommit: commit, sourceSHA256: sha))
            }
            for draft in drafts {
                let project = String(draft.bareID.prefix { $0.isUppercase })
                let parent = resolveParent(of: draft, project: project)
                let status: ItemStatus
                switch draft.box {
                case "~"?: status = .partial
                case "x"?, "X"?: status = .done
                default: status = .open
                }
                if draft.box == nil, !draft.isHeading {
                    note(.noCheckbox, line: draft.lines.start, id: draft.id, "A list lead with no checkbox. Status open by rule; read the text, it may say otherwise: \"\(draft.title)\"")
                }
                if draft.bareID.last?.isLowercase == true {
                    note(.letterSuffix, line: draft.lines.start, id: draft.id, "The letter is part of the ID; the parent comes from the dotted part (\(parent)).")
                }
                if let holder = draft.definedIn {
                    let sibling = holder == parent ? "" : " The parent is \(parent), so the holder is not the parent."
                    note(.inlineDefinition, line: draft.lines.start, id: draft.id, "Text stays in \(holder); this item has an empty body.\(sibling)")
                }
                var sameAs: [String] = []
                if let target = draft.statedSameAs {
                    if holders.contains(target) || retired.contains(target) {
                        sameAs = [target]
                        note(.statedSameAs, line: draft.lines.start, id: draft.id, "The whole text is \"= \(target)\", so same_as: [\(target)].")
                    } else {
                        note(.statedSameAs, line: draft.lines.start, id: draft.id, "The whole text is \"= \(target)\", but no such ID is known; no link set.")
                    }
                }
                items.append(Item(
                    id: draft.id, title: draft.title, kind: Importer.kind(of: draft.bareID), project: project, parent: parent,
                    rank: rank(under: parent), status: status, size: draft.size, markers: draft.markers, mentions: draft.mentions,
                    sameAs: sameAs, definedIn: draft.definedIn, conflictsWith: draft.conflictsWith, sourceCommit: commit, sourceSHA256: sha,
                    sourceLines: draft.lines, body: draft.body
                ))
            }
            registerRelations(items)
            return ImportResult(items: items, notes: notes, ambiguities: ambiguities, sourceSHA256: sha, sourceBytes: sourceBytes,
                                sourceLines: lines.count, commit: commit, expandedMentions: expandedMentions, truncatedTitles: truncatedTitles,
                                retired: retired, retiredScan: archiveScan)
        }

        private mutating func resolveParent(of draft: Draft, project: String) -> String {
            let dotted = Importer.dottedParent(draft.bareID)
            var at = dotted
            while let candidate = at, !holders.contains(candidate) { at = Importer.dottedParent(candidate) }
            let parent = at ?? project
            if draft.isHeading { return parent }
            let place = draft.physical ?? "the section \"\(draft.section)\""
            if let dotted, !holders.contains(dotted) {
                note(.missingIntermediate, line: draft.lines.start, id: draft.id, "\(dotted) is not defined here. Parent set to the nearest existing ancestor, \(parent). Physically under \(place).")
            } else if draft.physical != parent, draft.definedIn == nil {
                note(.position, line: draft.lines.start, id: draft.id, "The dotted ID says \(parent); physically under \(place). Parent set to \(parent).")
            }
            return parent
        }

        private mutating func registerRelations(_ items: [Item]) {
            let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let colliding = Set(items.compactMap(\.conflictsWith))
            for item in items {
                let line = item.sourceLines?.start
                if let parent = item.parent.flatMap({ byID[$0] }) {
                    if item.status == .done, parent.status.isOpen, parent.kind != .project, parent.kind != .segment {
                        note(.doneUnderOpen, line: line, id: item.id, "Done, under open \(parent.id). Carried as written.")
                    } else if item.status.isOpen, parent.status == .done {
                        note(.doneUnderOpen, line: line, id: item.id, "Open, under done \(parent.id). Carried as written.")
                    }
                    let skips = (item.kind == .category && parent.kind == .project)
                        || (item.kind == .assignment && (parent.kind == .project || parent.kind == .segment))
                    if skips {
                        note(.unusualKind, line: line, id: item.id, "Kind \(item.kind.rawValue), directly under the \(parent.kind.rawValue) \(parent.id).")
                    }
                }
                for target in item.mentions where colliding.contains(target) {
                    note(.ambiguousMention, line: line, id: item.id, "Mentions \(target), which two items claim. Kept on the bare ID, which may be the wrong one of the pair.")
                }
            }
        }
    }

    // MARK: Text rules, kept apart so the tests can reach them

    static func dottedParent(_ id: String) -> String? {
        id.lastIndex(of: ".").map { String(id[..<$0]) }
    }

    static func kind(of id: String) -> ItemKind {
        switch id.filter({ $0 == "." }).count {
        case 0: return .segment
        case 1: return .category
        default: return .assignment
        }
    }

    /// `= R4.6` as the whole of a definition's text: the plan stating that two IDs are one item.
    static func statedSameAs(in own: Scalars, letters: Set<String>) -> String? {
        var text = PlanLexer.string(own, 0..<own.count).trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, ".,;".contains(last) { text.removeLast() }
        guard text.hasPrefix("= ") else { return nil }
        let scalars = Array(text.dropFirst(2).unicodeScalars)
        return PlanLexer.idEnd(scalars, at: 0, letters: letters) == scalars.count ? PlanLexer.string(scalars, 0..<scalars.count) : nil
    }

    static func markerWords(in s: Scalars) -> [String] {
        PlanLexer.markerWords.filter { s.contains($0.0) }.map(\.1)
    }

    static func slug(_ title: String) -> String {
        var out = ""
        for scalar in title.lowercased().unicodeScalars {
            if scalar.isASCII, PlanLexer.isWord(scalar), scalar != "_" {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("-") {
                out += "-"
            }
        }
        let cut = out.prefix(48)
        let trimmed = cut.hasSuffix("-") ? cut.dropLast() : cut
        return trimmed.isEmpty ? "note" : String(trimmed)
    }

    static let sizeWindow = 320

    static func isSize(_ word: Substring) -> Bool {
        let parts = word.split(omittingEmptySubsequences: false) { $0 == "-" || $0 == "/" }
        guard (1...2).contains(parts.count) else { return false }
        return parts.allSatisfy { ["S", "M", "L", "XL"].contains($0) }
    }

    /// The first parenthesis in the window with a comma or semicolon part that is, or starts with, a
    /// size. A size elsewhere in a parenthesis ("web S, app S") is reported, not taken.
    static func readSize(in window: String) -> (size: String?, unclear: String?) {
        var unclear: String?
        var rest = window[...]
        while let open = rest.firstIndex(of: "("), let close = rest[open...].firstIndex(of: ")") {
            let inner = rest[rest.index(after: open)..<close]
            rest = rest[rest.index(after: close)...]
            if inner.contains("(") { continue }
            let flat = inner.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            for part in flat.split(whereSeparator: { $0 == "," || $0 == ";" }) {
                let words = part.split(separator: " ")
                guard let first = words.first, isSize(first) else { continue }
                if words.count == 1 || words[1].first?.isLowercase == true || words[1].first == "\\" {
                    return (String(first), nil)
                }
            }
            if unclear == nil, flat.split(whereSeparator: { " ,;".contains($0) }).contains(where: isSize) {
                unclear = flat
            }
        }
        return (nil, unclear)
    }

    /// A title is derived, so a human can read the outline; the verbatim text is the body. The bold
    /// lead when there is one, otherwise the first clause, capped at a word boundary.
    static func deriveTitle(after own: Scalars, boldLead: Bool) -> (title: String, truncated: Bool) {
        var rest = Substring(PlanLexer.string(own, 0..<own.count))
        var raw: String?
        if boldLead, let close = rest.range(of: "**") {
            let inner = clean(rest[..<close.lowerBound])
            if inner.isEmpty {
                rest = rest[close.upperBound...]
            } else {
                raw = inner
            }
        }
        if raw == nil {
            let flat = clean(rest)
            if flat.hasPrefix("**"), let close = flat.dropFirst(2).range(of: "**") {
                raw = String(flat[flat.index(flat.startIndex, offsetBy: 2)..<close.lowerBound])
            } else {
                let stops = [". ", ": ", "; "].compactMap { flat.range(of: $0)?.lowerBound }
                raw = stops.min().map { String(flat[..<$0]) } ?? flat
            }
        }
        var title = clean(raw![...])
        while let last = title.last, ".:,; ".contains(last) { title.removeLast() }
        if title.hasSuffix(")"), let open = title.lastIndex(of: "("),
           isSize(title[title.index(after: open)...].dropLast()) {
            title = String(title[..<open]).trimmingCharacters(in: .whitespaces)
        }
        guard title.count > 110 else { return (title, false) }
        let cut = title.prefix(110)
        let boundary = cut.lastIndex(of: " ") ?? cut.endIndex
        return (String(cut[..<boundary]) + "...", true)
    }

    private static func clean(_ text: Substring) -> String {
        let kept = String(String.UnicodeScalarView(text.unicodeScalars.filter { !PlanLexer.isMarker($0) && $0 != "\u{FE0F}" }))
        return kept.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
