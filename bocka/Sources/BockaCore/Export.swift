import Foundation

public struct ExportOptions: Equatable, Sendable {
    public var project: String?
    public var runsOn: String?
    public var bodies = false
    public var closedDays = 14

    public init(project: String? = nil, runsOn: String? = nil, bodies: Bool = false, closedDays: Int = 14) {
        self.project = project
        self.runsOn = runsOn
        self.bodies = bodies
        self.closedDays = closedDays
    }
}

/// The rendered text, with which item put each line there, so a refusal can name it.
public struct ExportOutput: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public var text: String
        public var item: String?
    }

    public var lines: [Line]

    public var text: String { lines.map(\.text).joined(separator: "\n") + "\n" }
}

/// What `--into` did to a file.
public struct ExportWrite: Equatable, Sendable {
    public var added = 0
    public var removed = 0
    public var unchanged = false

    public var summary: String {
        unchanged ? "unchanged" : "\(max(added, removed)) lines changed (\(added) added, \(removed) removed)"
    }
}

/// The plan as text for a reader who has no `bocka`, such as an agent on a box that reaches one
/// repository. `render` is pure: an unchanged plan gives the same bytes on every run.
public enum Export {
    public static let begin = "<!-- bocka:export begin -->"
    public static let end = "<!-- bocka:export end -->"

    private struct Row {
        var item: Item
        var depth: Int
        var isLeaf: Bool
    }

    public static func render(_ store: Store, log: [LogEntry], options: ExportOptions = ExportOptions()) -> ExportOutput {
        func keep(_ item: Item) -> Bool {
            guard let name = options.runsOn else { return true }
            return item.runsOn.isEmpty || item.runsOn.contains(name)
        }
        let scope = store.planOrder(project: options.project).filter(keep)
        let asOf = lastChange(scope, log: log)
        var rows: [Row] = []
        func walk(_ parent: String, depth: Int) {
            for child in store.outlineChildren(of: parent, showClosed: false) {
                guard keep(child) else {
                    walk(child.id, depth: depth)
                    continue
                }
                let index = rows.count
                rows.append(Row(item: child, depth: depth, isLeaf: false))
                walk(child.id, depth: depth + 1)
                rows[index].isLeaf = rows.count == index + 1
            }
        }
        for project in store.projects where options.project == nil || options.project == project.id {
            if options.project != nil {
                walk(project.id, depth: 0)
            } else if !store.outlineChildren(of: project.id, showClosed: false).isEmpty, keep(project) {
                rows.append(Row(item: project, depth: 0, isLeaf: false))
                walk(project.id, depth: 1)
            }
        }
        let shown = Set(rows.map(\.item.id))
        var lines = [ExportOutput.Line(text: header(store, options: options, asOf: asOf), item: nil), .init(text: "", item: nil)]
        if rows.isEmpty { lines.append(.init(text: "Nothing is open.", item: nil)) }
        for row in rows {
            let pad = String(repeating: "  ", count: row.depth)
            lines.append(.init(text: "\(pad)- \(summary(row.item, in: store, shown: shown))", item: row.item.id))
            if options.bodies, row.isLeaf {
                lines += bodyLines(row.item, in: store, shown: shown, pad: pad + "  ").map { .init(text: $0, item: row.item.id) }
            }
        }
        let closed = recentlyClosed(scope, asOf: asOf, days: options.closedDays)
        if !closed.isEmpty {
            lines += [.init(text: "", item: nil), .init(text: "### Closed recently", item: nil), .init(text: "", item: nil)]
            for item in closed {
                let note = item.statusNote.map { " (\($0))" } ?? ""
                lines.append(.init(text: "- \(item.id) \(item.status.rawValue): \(item.title)\(note)", item: item.id))
            }
        }
        return ExportOutput(lines: lines)
    }

    /// The time of the last logged change to anything in scope, else the newest closing date.
    private static func lastChange(_ scope: [Item], log: [LogEntry]) -> String? {
        let ids = Set(scope.map(\.id))
        return log.filter { $0.ids.contains(where: ids.contains) }.map(\.time).max() ?? scope.compactMap(\.closed).max()
    }

    private static func header(_ store: Store, options: ExportOptions, asOf: String?) -> String {
        let scope = options.project.map { "project \($0), \(store.item($0)?.title ?? $0)" } ?? "all projects"
        let filter = options.runsOn.map { ", items that run on \($0) or anywhere" } ?? ""
        let date = asOf.map { " as of \($0)" } ?? ""
        return "Generated from the plan of record (\(scope)\(filter))\(date). Edits belong in the plan, through the coordinator, not in this text."
    }

    private static func summary(_ item: Item, in store: Store, shown: Set<String>) -> String {
        var text = "\(item.id) \(item.title)"
        if let size = item.size { text += " (\(size))" }
        var parts: [String] = []
        if item.status == .partial { parts.append(item.statusNote.map { "partial: \($0)" } ?? "partial") }
        parts += condition(item, in: store, shown: shown)
        return parts.isEmpty ? text : "\(text): \(parts.joined(separator: "; "))"
    }

    /// The readiness in words. A container says only what it carries itself, and a child points at
    /// the holder instead of repeating it, unless the holder is not in this text.
    private static func condition(_ item: Item, in store: Store, shown: Set<String>) -> [String] {
        let readiness = store.readiness(of: item)
        let inherited = readiness.source != item.id
        let holder = readiness.source ?? item.id
        switch readiness.state {
        case .ready: return ["ready"]
        case .inProgress: return ["in progress: \(item.claimedBy ?? "")"]
        case .closed: return [item.status.rawValue]
        case .underClosed: return [readiness.reason]
        case .container: return carried(item, in: store, shown: shown)
        case .held:
            return [inherited && shown.contains(holder) ? "held by \(holder)" : readiness.reason]
        case .blocked:
            let targets = "blocked by \(names(readiness.targets, in: store, shown: shown))"
            if inherited {
                if shown.contains(holder) { return ["blocked via \(holder)"] }
                return readiness.fromMarker ? [readiness.reason] : ["\(holder) is \(targets)"]
            }
            return [readiness.fromMarker ? readiness.reason : targets]
        case .needsOwner:
            if inherited { return [shown.contains(holder) ? "needs the owner via \(holder)" : readiness.reason] }
            return item.ownerAsks.map { "needs the owner: \($0.text)" }
        }
    }

    /// What an item holds in its own fields, whatever its children do.
    private static func carried(_ item: Item, in store: Store, shown: Set<String>) -> [String] {
        var parts: [String] = []
        if let hold = item.hold {
            parts.append("held: \(hold)")
        } else if item.hasMarker("hold") {
            parts.append("held: \(Readiness.markerReason)")
        }
        let targets = store.openTargets(of: item, inside: Set(store.chain(item).map(\.id)))
        if !targets.isEmpty {
            parts.append("blocked by \(names(targets, in: store, shown: shown))")
        } else if item.hasMarker("blocked") {
            parts.append("blocked: \(Readiness.markerReason)")
        }
        return parts + item.ownerAsks.map { "needs the owner: \($0.text)" }
    }

    /// An ID the reader can find in this text, or with its title when they cannot.
    private static func names(_ ids: [String], in store: Store, shown: Set<String>) -> String {
        ids.map { id in
            guard !shown.contains(id), let title = store.item(id)?.title else { return id }
            return "\(id) \(title)"
        }.joined(separator: ", ")
    }

    private static func bodyLines(_ item: Item, in store: Store, shown: Set<String>, pad: String) -> [String] {
        if item.body.isEmpty, let holder = item.definedIn {
            if store.item(holder) != nil { return ["\(pad)The text is in \(names([holder], in: store, shown: shown))."] }
            let note = store.notes.first { $0.name == holder }?.title ?? holder
            return ["\(pad)The text is in the note \(note)."]
        }
        var lines = item.body.components(separatedBy: "\n").map(trimmedEnd)
        while lines.last?.isEmpty == true { lines.removeLast() }
        return lines.map { $0.isEmpty ? "" : pad + $0 }
    }

    private static func trimmedEnd(_ line: String) -> String {
        var text = Substring(line)
        while let last = text.last, last.isWhitespace { text.removeLast() }
        return String(text)
    }

    private static func recentlyClosed(_ scope: [Item], asOf: String?, days: Int) -> [Item] {
        guard let asOf, let last = day(asOf), let first = Calendar.utc.date(byAdding: .day, value: -days, to: last) else { return [] }
        return scope.filter { item in
            guard let closed = item.closed.flatMap(day) else { return false }
            return closed >= first && closed <= last
        }
    }

    static func day(_ text: String) -> Date? {
        let parts = text.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.utc.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}

extension Calendar {
    static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        return calendar
    }()
}

extension Export {
    /// A file's lines with their endings. The ranges cover the whole file, so nothing is lost.
    private static func lineRanges(_ bytes: [UInt8]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var start = 0
        for (index, byte) in bytes.enumerated() where byte == 0x0A {
            ranges.append(start..<(index + 1))
            start = index + 1
        }
        if start < bytes.count { ranges.append(start..<bytes.count) }
        return ranges
    }

    private static func isMarker(_ line: String, _ marker: String) -> Bool {
        line.trimmingCharacters(in: .whitespacesAndNewlines) == marker
    }

    private static var addMarkers: String {
        "Add these two lines where the text belongs:\n\(begin)\n\(end)"
    }

    /// The file with the text between its markers replaced. Refuses rather than guess a place.
    public static func splice(_ output: ExportOutput, into bytes: [UInt8], name: String) throws -> (bytes: [UInt8], write: ExportWrite) {
        if let line = output.lines.first(where: { isMarker($0.text, begin) || isMarker($0.text, end) }) {
            throw StoreError("\(line.item ?? "the export") quotes a marker line, which would break the file")
        }
        let ranges = lineRanges(bytes)
        let texts = ranges.map { String(decoding: bytes[$0], as: UTF8.self) }
        let begins = texts.indices.filter { isMarker(texts[$0], begin) }
        let ends = texts.indices.filter { isMarker(texts[$0], end) }
        if begins.isEmpty { throw StoreError("\(name) has no begin marker. \(addMarkers)") }
        if ends.isEmpty { throw StoreError("\(name) has no end marker. \(addMarkers)") }
        if begins.count > 1 { throw StoreError("\(name) has the begin marker \(begins.count) times. Keep one pair:\n\(begin)\n\(end)") }
        if ends.count > 1 { throw StoreError("\(name) has the end marker \(ends.count) times. Keep one pair:\n\(begin)\n\(end)") }
        guard let open = begins.first, let close = ends.first, open < close else {
            throw StoreError("\(name) has the end marker before the begin marker. They go in this order:\n\(begin)\n\(end)")
        }
        // The new text takes the line ending of the marker above it, so a CRLF file stays one.
        let ending = texts[open].hasSuffix("\r\n") ? "\r\n" : "\n"
        let inner = Array(output.lines.map { $0.text + ending }.joined().utf8)
        let from = ranges[open].upperBound
        let to = ranges[close].lowerBound
        let current = Array(bytes[from..<to])
        if current == inner { return (bytes, ExportWrite(unchanged: true)) }
        let change = lineRanges(inner).map { String(decoding: inner[$0], as: UTF8.self) }
            .difference(from: lineRanges(current).map { String(decoding: current[$0], as: UTF8.self) })
        return (Array(bytes[..<from]) + inner + Array(bytes[to...]), ExportWrite(added: change.insertions.count, removed: change.removals.count))
    }

    /// Replaces the text between the markers of an existing file, atomically, or writes nothing. A
    /// store that did not fully load is refused: the text would leave out what it could not read.
    public static func write(_ output: ExportOutput, from store: Store, into url: URL) throws -> ExportWrite {
        if let reason = store.readOnlyReason { throw StoreError(reason) }
        let target = url.resolvingSymlinksInPath()
        guard let data = FileManager.default.contents(atPath: target.path) else {
            throw StoreError("\(url.path) is not there. \(addMarkers)")
        }
        let result = try splice(output, into: [UInt8](data), name: url.lastPathComponent)
        if result.write.unchanged { return result.write }
        let temp = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data(result.bytes).write(to: temp)
        if let mode = try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] {
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: temp.path)
        }
        guard rename(temp.path, target.path) == 0 else {
            throw StoreError("cannot write \(target.path): \(String(cString: strerror(errno)))")
        }
        return result.write
    }
}
