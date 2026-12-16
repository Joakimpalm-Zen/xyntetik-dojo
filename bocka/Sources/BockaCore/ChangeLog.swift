#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The system's `read`, under a name the log's own `read` does not hide.
private func systemRead(_ file: Int32, _ into: UnsafeMutableRawPointer, _ count: Int) -> Int { read(file, into, count) }

/// A field's value in the log: text, or a list.
public enum LogValue: Codable, Equatable, Sendable {
    case text(String)
    case list([String])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let words = try? container.decode([String].self) {
            self = .list(words)
        } else {
            self = .text(try container.decode(String.self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let text): try container.encode(text)
        case .list(let words): try container.encode(words)
        }
    }

    var shown: String {
        switch self {
        case .text(let text): return text
        case .list(let words): return "[\(words.joined(separator: ", "))]"
        }
    }
}

public struct FieldChange: Codable, Equatable, Sendable {
    public var id: String
    public var field: String
    /// Absent when the field did not exist before, as on a new item.
    public var before: LogValue?
    public var after: LogValue?
}

/// One line of the log: one operation.
public struct LogEntry: Codable, Equatable, Sendable {
    public var time: String
    public var actor: String
    public var op: String
    public var ids: [String]
    public var changes: [FieldChange]
}

/// When a claim was last renewed, and for how long, read from the log. The log stays history: this
/// feeds one flag in `bocka active` and no action, so a lost line costs a flag and nothing else.
/// It says a claim was not renewed. Whether the session behind it is alive, Bocka cannot see.
public struct ClaimLease: Equatable, Sendable {
    public static let ttlField = "claim_ttl"
    public static let defaultTTL = 4 * 3600
    private static let clockStarts: Set<String> = ["claim", "redo claim", "undo release"]
    /// The operations a lease is read from. No other line of the log can change one.
    public static let ops: Set<String> = clockStarts.union(["renew"])

    /// The log time of the claim or renewal.
    public var renewed: String
    public var ttl: Int

    /// `30m`, `4h` or `2d` in seconds. Nil for anything else.
    public static func seconds(_ text: String) -> Int? {
        let scales: [Character: Int] = ["m": 60, "h": 3600, "d": 86400]
        guard let unit = text.last, let scale = scales[unit] else { return nil }
        let digits = text.dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }), let count = Int(digits), count > 0 else { return nil }
        return count * scale
    }

    /// The lease of every item the log has a claim for. Entries in any order: time decides.
    public static func read(_ entries: [LogEntry]) -> [String: ClaimLease] {
        var leases: [String: ClaimLease] = [:]
        for entry in entries.sorted(by: { $0.time < $1.time }) where clockStarts.contains(entry.op) || entry.op == "renew" {
            for id in entry.ids {
                let kept = entry.op == "renew" ? leases[id]?.ttl : nil
                let given = entry.changes.first { $0.id == id && $0.field == ttlField }?.after?.shown
                leases[id] = ClaimLease(renewed: entry.time, ttl: given.flatMap(seconds) ?? kept ?? defaultTTL)
            }
        }
        return leases
    }

    /// Whether these entries, the newest part of a log, already decide the lease of every one of
    /// `ids`, so that no older line could change it. A lease is the time of the item's last claim or
    /// renewal and a TTL; a renewal that names no TTL keeps the one before it, so the lines are
    /// followed back to a claim or to a TTL that is named.
    public static func decided(_ ids: Set<String>, by entries: [LogEntry]) -> Bool {
        var decided = Set<String>()
        for entry in entries.sorted(by: { $0.time < $1.time }) where ops.contains(entry.op) {
            for id in entry.ids where ids.contains(id) {
                let given = entry.changes.first { $0.id == id && $0.field == ttlField }?.after?.shown
                if entry.op != "renew" || given.flatMap(seconds) != nil { decided.insert(id) }
            }
        }
        return decided == ids
    }

    /// The leases of these items, read from the plan's log without decoding any line but a claim's or
    /// a renewal's, and without opening a month older than the ones that decide them. The same
    /// leases `read` gives for the whole log, for these items.
    public static func read(_ dir: URL, of ids: Set<String>) -> [String: ClaimLease] {
        guard !ids.isEmpty else { return [:] }
        return read(ChangeLog.read(dir, ops: ops, enough: { decided(ids, by: $0) })).filter { ids.contains($0.key) }
    }

    /// Seconds since the last renewal once that is past the TTL, else nil. A time that does not parse
    /// is never overdue: the log must never stop anything, or raise a false alarm.
    public func overdue(at now: Date) -> Int? {
        guard let since = ISO8601DateFormatter().date(from: renewed) else { return nil }
        let age = Int(now.timeIntervalSince(since))
        return age > ttl ? age : nil
    }

    public static func words(_ seconds: Int) -> String {
        let hours = seconds / 3600, minutes = seconds % 3600 / 60
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }
}

/// History without git: `log/<YYYY-MM>.jsonl` in the store, one line per operation, append-only.
/// It is a record and never the source of truth: a store loads and checks without it.
public enum ChangeLog {
    public static let folder = "log"

    /// What changed, field by field, from the file bytes on each side of a change set.
    public static func fieldChanges(_ set: ChangeSet) -> (ids: [String], changes: [FieldChange]) {
        var ids: [String] = []
        var sides: [String: (before: [String: LogValue], after: [String: LogValue])] = [:]
        /// An item names itself. A note has no id, so its file stem stands for one.
        func read(_ bytes: [UInt8]?, at path: String) -> (id: String, fields: [String: LogValue])? {
            guard let bytes, let parsed = try? FrontMatter.parse(bytes) else { return nil }
            let id: String
            if case .scalar(let own)? = parsed.fields["id"] {
                id = own
            } else if path.hasPrefix("notes/") {
                id = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            } else {
                return nil
            }
            var fields = parsed.fields.mapValues { value -> LogValue in
                switch value {
                case .scalar(let text): return .text(text)
                case .list(let words): return .list(words)
                }
            }
            if !parsed.body.isEmpty { fields["body"] = .text(parsed.body) }
            return (id, fields)
        }
        func note(_ id: String) {
            if !ids.contains(id) { ids.append(id) }
        }
        for change in set.changes {
            if let side = read(change.before, at: change.path) {
                note(side.id)
                sides[side.id, default: ([:], [:])].before = side.fields
            }
            if let side = read(change.after, at: change.path) {
                note(side.id)
                sides[side.id, default: ([:], [:])].after = side.fields
            }
        }
        var changes: [FieldChange] = []
        for id in ids {
            guard let side = sides[id] else { continue }
            for key in Set(side.before.keys).union(side.after.keys).sorted() where side.before[key] != side.after[key] {
                changes.append(FieldChange(id: id, field: key, before: side.before[key], after: side.after[key]))
            }
        }
        return (ids, changes)
    }

    static func monthFile(_ dir: URL, time: String) -> URL {
        dir.appendingPathComponent("\(folder)/\(time.prefix(7)).jsonl")
    }

    /// One write of one line, so two writers on this machine cannot interleave inside a line.
    public static func append(_ entry: LogEntry, to dir: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = [UInt8](try encoder.encode(entry))
        line.append(0x0A)
        let url = monthFile(dir, time: entry.time)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let file = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard file >= 0 else { throw StoreError("cannot open \(url.path): \(String(cString: strerror(errno)))") }
        defer { close(file) }
        let written = line.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
        guard written == line.count else { throw StoreError("cannot write \(url.path): \(String(cString: strerror(errno)))") }
    }

    /// The month a sync client's copy of a log file belongs to. A copy keeps the real name and adds
    /// to it (`2026-11.jsonl 2.jsonl`, `2026-11-conflict.jsonl`), so its first seven characters name the month.
    public static func monthOfCopy(_ name: String) -> String? {
        guard name.hasSuffix(".jsonl"), !name.hasPrefix(".") else { return nil }
        let stem = String(name.dropLast(6))
        guard !FileShape.isLogStem(stem), stem.count > 7 else { return nil }
        let month = String(stem.prefix(7))
        return FileShape.isLogStem(month) ? month : nil
    }

    private static func lines(_ url: URL) -> [Data]? {
        FileManager.default.contents(atPath: url.path).map { $0.split(separator: 0x0A).map { Data($0) } }
    }

    /// Calls `body` with each line of a file that is not empty and the line's place in the file, in the
    /// file's order. The file is read
    /// in blocks and never held whole: a month of a busy plan is a hundred megabytes, and most
    /// readers want a few of its lines. The bytes are the reader's own only for the length of the call.
    /// Returns false when the file cannot be opened.
    @discardableResult
    static func eachLine(of url: URL, block: Int = 1 << 20, _ body: (UnsafeRawBufferPointer, Int) -> Void) -> Bool {
        let file = open(url.path, O_RDONLY)
        guard file >= 0 else { return false }
        defer { close(file) }
        var buffer = [UInt8](repeating: 0, count: max(block, 1))
        var held = 0   // the bytes of a line that has not ended yet, at the front of the buffer
        var place = 0  // where in the file the front of the buffer is
        while true {
            // a line longer than the buffer: the buffer grows to hold it
            if held == buffer.count { buffer.append(contentsOf: repeatElement(0, count: buffer.count)) }
            let space = buffer.count - held
            let got = buffer.withUnsafeMutableBytes { systemRead(file, $0.baseAddress! + held, space) }
            if got < 0 && errno == EINTR { continue }
            guard got > 0 else { break }
            let filled = held + got
            var start = 0
            buffer.withUnsafeBytes { bytes in
                let base = bytes.baseAddress!
                var from = held   // nothing before this was a line's end
                while from < filled, let found = memchr(base + from, 0x0A, filled - from) {
                    let end = base.distance(to: UnsafeRawPointer(found))
                    if end > start { body(UnsafeRawBufferPointer(rebasing: bytes[start..<end]), place + start) }
                    start = end + 1
                    from = start
                }
            }
            held = filled - start
            place += start
            if start > 0 && held > 0 {
                buffer.withUnsafeMutableBytes { _ = memmove($0.baseAddress!, $0.baseAddress! + start, held) }
            }
        }
        // a last line that never got its newline
        if held > 0 { buffer.withUnsafeBytes { body(UnsafeRawBufferPointer(rebasing: $0[0..<held]), place) } }
        return true
    }

    /// A line that can be wanted: where it is in its month file, and its time.
    private struct Wanted {
        var place: Int
        var length: Int
        var time: String
        /// Set when the line had to be decoded to learn its time.
        var entry: LogEntry?
    }

    /// The line's bytes, read from its place.
    private static func bytes(of line: Wanted, in file: Int32) -> Data? {
        guard file >= 0, line.length > 0 else { return nil }
        var data = Data(count: line.length)
        var got = 0
        while got < line.length {
            let count = data.withUnsafeMutableBytes { pread(file, $0.baseAddress! + got, line.length - got, off_t(line.place + got)) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return nil }
            got += count
        }
        return data
    }

    /// A number that two copies of one line share. Lines that share it are then compared byte for
    /// byte, so it only has to be cheap: the length and the two ends, where the time and the actor are.
    private static func mark(of line: UnsafeRawBufferPointer) -> Int {
        var hasher = Hasher()
        hasher.combine(line.count)
        hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: line.prefix(48)))
        hasher.combine(bytes: UnsafeRawBufferPointer(rebasing: line.suffix(96)))
        return hasher.finalize()
    }

    private static func isSame(_ line: UnsafeRawBufferPointer, as earlier: Wanted, in file: Int32) -> Bool {
        guard earlier.length == line.count, let other = bytes(of: earlier, in: file), let base = line.baseAddress else { return false }
        return other.withUnsafeBytes { memcmp($0.baseAddress!, base, line.count) == 0 }
    }

    /// Whether the bytes hold the needle.
    static func holds(_ line: UnsafeRawBufferPointer, _ needle: [UInt8]) -> Bool {
        guard let base = line.baseAddress, !needle.isEmpty else { return needle.isEmpty }
        return needle.withUnsafeBytes { memmem(base, line.count, $0.baseAddress!, $0.count) != nil }
    }

    private static let opKey = Array("\"op\":\"".utf8)
    private static let timeKey = Array("\"time\":\"".utf8)

    /// The operation a line records, read from its bytes without decoding it, or nil when the bytes
    /// do not say (the line is decoded then, and its own `op` decides). A quote inside a JSON string
    /// is escaped, so these bytes are only ever the key itself. Bocka writes a line's keys in order,
    /// which puts `op` near the end: the end is looked at first, and the whole line only if it is not there.
    static func op(ofLine line: UnsafeRawBufferPointer) -> String? { text(after: opKey, in: line) }

    /// The time a line records, read from its bytes in the same way, or nil when the bytes do not say.
    static func time(ofLine line: UnsafeRawBufferPointer) -> String? { text(after: timeKey, in: line) }

    private static func text(after key: [UInt8], in line: UnsafeRawBufferPointer) -> String? {
        guard let base = line.baseAddress else { return nil }
        let window = min(line.count, 160)
        let found = key.withUnsafeBytes { key -> UnsafeMutableRawPointer? in
            memmem(base + (line.count - window), window, key.baseAddress!, key.count)
                ?? (window < line.count ? memmem(base, line.count, key.baseAddress!, key.count) : nil)
        }
        guard let found else { return nil }
        let from = base.distance(to: UnsafeRawPointer(found)) + key.count
        var to = from
        while to < line.count, line[to] != 0x22 {
            if line[to] == 0x5C { return nil }   // an escape: leave it to the decoder
            to += 1
        }
        guard to < line.count else { return nil }
        return String(decoding: UnsafeRawBufferPointer(rebasing: line[from..<to]), as: UTF8.self)
    }

    /// A sync client that sees the log change on two sides keeps one side as a copy beside
    /// the month file, and a line can be in the copy alone (seen with one of 46 status changes
    /// written within 20 seconds). The log is append-only and each line stands alone, so the copy's
    /// lines belong in the month file: the ones it lacks are appended, the same way every line is
    /// written, and the copy is removed once each of its lines reads back from the month file.
    /// `read` puts a late line in its place by time. A copy with a line that is not an entry (cut
    /// inside a line, or not a log at all) is left for a person, and stays reported.
    /// Called under the mutator's write lock, before a change's own line. Returns what it folded.
    @discardableResult
    public static func foldConflictCopies(in dir: URL) -> [String] {
        let fm = FileManager.default
        let logDir = dir.appendingPathComponent(folder)
        let decoder = JSONDecoder()
        var folded: [String] = []
        for name in ((try? fm.contentsOfDirectory(atPath: logDir.path)) ?? []).sorted() {
            guard let month = monthOfCopy(name) else { continue }
            let copyURL = logDir.appendingPathComponent(name)
            let monthURL = logDir.appendingPathComponent("\(month).jsonl")
            guard let copy = lines(copyURL), !copy.isEmpty,
                  copy.allSatisfy({ (try? decoder.decode(LogEntry.self, from: $0)) != nil }) else { continue }
            var have = Set(lines(monthURL) ?? [])
            var missing = Data()
            for line in copy where have.insert(line).inserted {
                missing.append(line)
                missing.append(0x0A)
            }
            if !missing.isEmpty {
                // a month file that ends inside a line gets its newline first, so no line is glued to it
                if let last = fm.contents(atPath: monthURL.path)?.last, last != 0x0A { missing.insert(0x0A, at: 0) }
                let file = open(monthURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
                guard file >= 0 else { continue }
                let written = missing.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
                close(file)
                guard written == missing.count else { continue }
            }
            let now = Set(lines(monthURL) ?? [])
            guard copy.allSatisfy(now.contains) else { continue }
            if (try? fm.removeItem(at: copyURL)) != nil { folded.append("\(folder)/\(name)") }
        }
        return folded
    }

    /// Latest first. A line that does not parse is skipped: the log must never stop anything.
    /// `containing` keeps only lines whose bytes hold that text, before any is decoded: a cheap way to read
    /// the few lines of one kind out of a long log.
    /// A line that is in the file twice is read once, and a line that was written late (folded in
    /// from a sync copy) is read at its time, not at its place in the file.
    /// `ops` keeps only the entries of those operations, told from a line's bytes before any is
    /// decoded. `enough` is asked after each month, newest first, with what has been read so far:
    /// when it says yes, no older month is opened.
    public static func read(_ dir: URL, id: String? = nil, since: String? = nil, limit: Int? = nil, containing: String? = nil,
                            ops: Set<String>? = nil, enough: (([LogEntry]) -> Bool)? = nil) -> [LogEntry] {
        readMonths(dir, id: id, since: since, limit: limit, containing: containing, ops: ops, enough: enough).entries
    }

    /// `read`, and which month files it opened.
    static func readMonths(_ dir: URL, id: String? = nil, since: String? = nil, limit: Int? = nil, containing: String? = nil,
                           ops: Set<String>? = nil, enough: (([LogEntry]) -> Bool)? = nil) -> (entries: [LogEntry], months: [String]) {
        let fm = FileManager.default
        let logDir = dir.appendingPathComponent(folder)
        let names = ((try? fm.contentsOfDirectory(atPath: logDir.path)) ?? [])
            .filter { $0.hasSuffix(".jsonl") && FileShape.isLogStem(String($0.dropLast(6))) }
            .sorted(by: >)
        let decoder = JSONDecoder()
        var entries: [LogEntry] = []
        var months: [String] = []
        let needle = containing.map { Array($0.utf8) }
        // An ID as a line's bytes hold it, when it is one that JSON writes as it stands.
        let idNeedle = id.flatMap { id in id.utf8.allSatisfy { $0 > 0x20 && $0 < 0x7F && $0 != 0x22 && $0 != 0x5C && $0 != 0x2F } ? Array("\"\(id)\"".utf8) : nil }
        for name in names {
            // A month file holds the entries of its month: a line is written to the file its own time
            // names. So a month before the one `since` is in has nothing, and neither has any older.
            if let since, since.utf8.count >= 7, String(name.prefix(7)) < String(since.prefix(7)) { break }
            let url = logDir.appendingPathComponent(name)

            // First the month as bytes: which lines can be wanted, where each is, and its time. Nothing
            // is decoded here but a line whose bytes do not say its time.
            var lines: [Wanted] = []
            var same: [Int: [Int]] = [:]   // lines that may be one line written twice, by a mark of their bytes
            var ordered = true
            let reader = open(url.path, O_RDONLY)
            defer { if reader >= 0 { close(reader) } }
            let opened = eachLine(of: url) { line, place in
                if let ops, let op = op(ofLine: line), !ops.contains(op) { return }
                if let needle, !holds(line, needle) { return }
                if let idNeedle, !holds(line, idNeedle) { return }
                // a line that is in the file twice is read once, where it first stands
                let mark = mark(of: line)
                if let earlier = same[mark], earlier.contains(where: { isSame(line, as: lines[$0], in: reader) }) { return }
                var wanted = Wanted(place: place, length: line.count, time: "", entry: nil)
                if let time = time(ofLine: line) {
                    wanted.time = time
                } else if let entry = try? decoder.decode(LogEntry.self, from: Data(line)) {
                    wanted.time = entry.time
                    wanted.entry = entry
                } else {
                    return   // not an entry: skipped, the log must never stop anything
                }
                if let last = lines.last, wanted.time < last.time { ordered = false }
                same[mark, default: []].append(lines.count)
                lines.append(wanted)
            }
            guard opened else { continue }
            months.append(name)
            if !ordered {
                // by time, and by place in the file within one second, whatever the sort does with ties
                lines = lines.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }.map(\.element)
            }

            // Then the newest first, decoding only as far as is asked for.
            for wanted in lines.reversed() {
                if let limit, entries.count >= limit { break }
                if let since, wanted.time < since { break }   // by time now: everything before it is older
                guard let entry = wanted.entry ?? bytes(of: wanted, in: reader).flatMap({ try? decoder.decode(LogEntry.self, from: $0) }) else { continue }
                if let ops, !ops.contains(entry.op) { continue }
                if let id, !entry.ids.contains(id) { continue }
                if let since, entry.time < since { continue }
                entries.append(entry)
            }
            if let limit, entries.count >= limit { break }
            if let enough, enough(entries) { break }
        }
        return (limit.map { Array(entries.prefix($0)) } ?? entries, months)
    }

    /// One readable line per field, for `bocka log` and the History section.
    public static func describe(_ change: FieldChange) -> String {
        if change.field == "body" {
            let before = change.before.map { "\($0.shown.count) characters" } ?? "nothing"
            let after = change.after.map { "\($0.shown.count) characters" } ?? "nothing"
            return "body: \(before) to \(after)"
        }
        switch (change.before, change.after) {
        case (let before?, let after?): return "\(change.field): \(before.shown) to \(after.shown)"
        case (nil, let after?): return "\(change.field): \(after.shown)"
        case (let before?, nil): return "\(change.field): \(before.shown) removed"
        case (nil, nil): return change.field
        }
    }

    /// The lines under a headline. A new item would list every field, so it shows only its title.
    /// For one item the ID is left out, since the reader knows which item this is.
    public static func lines(_ entry: LogEntry, id: String? = nil) -> [String] {
        entry.changes
            .filter { id == nil || $0.id == id }
            .filter { !(entry.op.hasPrefix("create") && $0.field != "title") }
            .map { id == nil ? "\($0.id) \(describe($0))" : describe($0) }
    }

    public static func headline(_ entry: LogEntry) -> String {
        let time = entry.time.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "").prefix(16)
        return "\(time) \(entry.actor) \(entry.op) \(entry.ids.prefix(4).joined(separator: ", "))\(entry.ids.count > 4 ? " and \(entry.ids.count - 4) more" : "")"
    }
}
