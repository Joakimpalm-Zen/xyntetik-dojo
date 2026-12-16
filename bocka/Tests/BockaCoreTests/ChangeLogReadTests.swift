import Foundation
import Testing
@testable import BockaCore

/// The log is the largest thing in a plan by far, and a reader of the present claims wants a few of
/// its lines. These hold that it is read in blocks, that a line that cannot be wanted is told from
/// its bytes, that a month older than the ones that decide the answer is not opened, and that the
/// answer is the one the whole log gives.
@Suite struct ChangeLogReadTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-logread-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(ChangeLog.folder), withIntermediateDirectories: true)
        return dir
    }

    private func entry(_ time: String, _ op: String, _ id: String, by: String = "worker", ttl: String? = nil, pane: String? = nil, body: String? = nil) -> LogEntry {
        var changes: [FieldChange] = []
        if op == "claim" { changes.append(FieldChange(id: id, field: "claimed_by", before: nil, after: .text(by))) }
        if let ttl { changes.append(FieldChange(id: id, field: ClaimLease.ttlField, before: nil, after: .text(ttl))) }
        if let pane {
            changes.append(FieldChange(id: id, field: ClaimPlace.paneField, before: nil, after: .text(pane)))
            changes.append(FieldChange(id: id, field: ClaimPlace.machineField, before: nil, after: .text("builder")))
        }
        if let body { changes.append(FieldChange(id: id, field: "body", before: nil, after: .text(body))) }
        return LogEntry(time: time, actor: by, op: op, ids: [id], changes: changes)
    }

    private func lines(of url: URL, block: Int) -> [String] {
        var found: [String] = []
        ChangeLog.eachLine(of: url, block: block) { line, _ in found.append(String(decoding: line, as: UTF8.self)) }
        return found
    }

    @Test func aFileIsReadLineByLineWhateverTheBlock() throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("lines")
        let long = String(repeating: "x", count: 5000)
        let text = "one\n\ntwo two\n\(long)\n\n\nthree\nlast, with no newline"
        try Data(text.utf8).write(to: url)
        let want = text.split(separator: "\n").map(String.init)
        // a block smaller than a line, one that ends on a newline, one larger than the file
        for block in [1, 4, 7, 64, 5001, 1 << 20] {
            #expect(lines(of: url, block: block) == want, "block \(block)")
        }
        try Data("ends with one\n".utf8).write(to: url)
        #expect(lines(of: url, block: 5) == ["ends with one"])
        try Data().write(to: url)
        #expect(lines(of: url, block: 5).isEmpty)
        #expect(!ChangeLog.eachLine(of: dir.appendingPathComponent("not there")) { _, _ in })
    }

    private func op(_ line: String) -> String? {
        Array(line.utf8).withUnsafeBytes { ChangeLog.op(ofLine: $0) }
    }

    /// The line as the log writes it.
    private func written(_ entry: LogEntry) throws -> String {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        try ChangeLog.append(entry, to: dir)
        return try #require(lines(of: ChangeLog.monthFile(dir, time: entry.time), block: 1 << 20).first)
    }

    @Test func aLinesOperationIsToldFromItsBytes() throws {
        #expect(op(try written(entry("2026-11-06T07:00:00Z", "redo claim", "R1.3"))) == "redo claim")
        // A body that quotes a log line: inside a string the quotes are escaped, so it is not the key.
        let quoting = try written(entry("2026-11-06T07:00:00Z", "edit", "R1.3", body: #"it said {"op":"claim","time":"x"} and more"#))
        #expect(quoting.contains(#"\"op\":\"claim\""#))
        #expect(op(quoting) == "edit")
        // and at the very end of a long line, where the end is looked at first
        #expect(op(try written(entry("2026-11-06T07:00:00Z", "edit", "R1.3", body: String(repeating: "z", count: 3000)))) == "edit")
        // The key far from the end, as another writer might put it: the whole line is looked at.
        #expect(op(#"{"op":"renew","time":"2026-11-06T07:00:00Z","note":""# + String(repeating: "y", count: 400) + #""}"#) == "renew")
        // Nothing to go by: nil, and the decoder decides.
        #expect(op(#"{"time":"2026-11-06T07:00:00Z"}"#) == nil)
        // an escape inside the value is left to the decoder
        let backslash = String(UnicodeScalar(92))
        #expect(op(#"{"op":"cla"# + backslash + #"u0069m","time":"x"}"#) == nil)
        #expect(op(#"{"op":"claim"#) == nil)
        #expect(op("") == nil)
    }

    /// Two months with claims, renewals, long edits, a line written twice and a line written late.
    private func plan() throws -> URL {
        let dir = try folder()
        let long = String(repeating: "A long body. ", count: 400)
        for e in [
            entry("2026-10-03T08:00:00Z", "claim", "R1.1", ttl: "12h", pane: "worker"),
            entry("2026-10-03T09:00:00Z", "edit", "R1.1", body: long + #"and "op":"claim" in the text"#),
            entry("2026-10-04T08:00:00Z", "claim", "R1.2", by: "helper", pane: "helper"),
            entry("2026-10-05T08:00:00Z", "claim", "R1.4", ttl: "1d"),
            entry("2026-10-06T08:00:00Z", "release", "R1.4"),
            entry("2026-11-01T08:00:00Z", "renew", "R1.1"),
            entry("2026-11-02T08:00:00Z", "edit", "R1.2", body: long),
            entry("2026-11-03T08:00:00Z", "claim", "R1.3", ttl: "2h", pane: "worker"),
            entry("2026-11-04T08:00:00Z", "renew", "R1.3", ttl: "6h"),
            entry("2026-11-05T08:00:00Z", "undo release", "R1.4"),
            entry("2026-11-06T08:00:00Z", "renew", "R1.5", ttl: "soon"),
            // written late: an older time after a newer one, as a line folded in from a sync copy is
            entry("2026-11-03T12:00:00Z", "renew", "R1.3"),
        ] { try ChangeLog.append(e, to: dir) }
        // the same line twice in the file
        try ChangeLog.append(entry("2026-11-01T08:00:00Z", "renew", "R1.1"), to: dir)
        return dir
    }

    @Test func entriesOfSomeOperationsAreTheWholeLogsEntriesOfThem() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let all = ChangeLog.read(dir)
        #expect(all.count == 12)
        for ops in [ClaimLease.ops, ["edit"], ["release", "renew"], ["nothing of the kind"]] as [Set<String>] {
            #expect(ChangeLog.read(dir, ops: ops) == all.filter { ops.contains($0.op) }, "\(ops)")
        }
        #expect(ChangeLog.read(dir, limit: 1, ops: ["edit"]).map(\.ids) == [["R1.2"]])
        #expect(ChangeLog.read(dir, id: "R1.3", ops: ClaimLease.ops).map(\.time)
            == ["2026-11-04T08:00:00Z", "2026-11-03T12:00:00Z", "2026-11-03T08:00:00Z"])
    }

    @Test func theLeasesOfSomeItemsAreTheWholeLogsLeasesOfThem() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let whole = ClaimLease.read(ChangeLog.read(dir))
        let ids: Set<String> = ["R1.1", "R1.2", "R1.3", "R1.4", "R1.5", "R9.9"]
        for some in [ids, ["R1.3"], ["R1.1"], ["R1.4", "R1.3"], ["R1.5"], ["R9.9"], []] as [Set<String>] {
            let found = ClaimLease.read(dir, of: some)
            #expect(Set(found.keys) == some.intersection(whole.keys), "\(some)")
            for id in some { #expect(found[id] == whole[id], "\(id) of \(some)") }
        }
        // what the lines say, so that the comparison above is not two wrong answers agreeing
        #expect(whole["R1.1"] == ClaimLease(renewed: "2026-11-01T08:00:00Z", ttl: 12 * 3600))   // the renewal keeps October's TTL
        #expect(whole["R1.3"] == ClaimLease(renewed: "2026-11-04T08:00:00Z", ttl: 6 * 3600))    // by time, not by place in the file
        #expect(whole["R1.4"] == ClaimLease(renewed: "2026-11-05T08:00:00Z", ttl: ClaimLease.defaultTTL))
        #expect(whole["R1.5"] == ClaimLease(renewed: "2026-11-06T08:00:00Z", ttl: ClaimLease.defaultTTL))
    }

    private func months(for ids: Set<String>, in dir: URL) -> [String] {
        ChangeLog.readMonths(dir, ops: ClaimLease.ops, enough: { ClaimLease.decided(ids, by: $0) }).months
    }

    @Test func aMonthOlderThanTheOnesThatDecideIsNotOpened() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let november = ["2026-11.jsonl"], both = ["2026-11.jsonl", "2026-10.jsonl"]
        #expect(months(for: ["R1.3"], in: dir) == november)            // claimed in November
        #expect(months(for: ["R1.4"], in: dir) == november)            // a release undone starts the clock
        #expect(months(for: ["R1.3", "R1.4"], in: dir) == november)
        #expect(months(for: ["R1.1"], in: dir) == both)                // renewed without a TTL: October's claim names it
        #expect(months(for: ["R1.2"], in: dir) == both)                // nothing in November
        #expect(months(for: ["R1.5"], in: dir) == both)                // a TTL that is no TTL decides nothing
        #expect(months(for: ["R1.3", "R1.1"], in: dir) == both)
        #expect(months(for: ["R9.9"], in: dir) == both)                // never claimed: every month, and then nothing
        // with nobody to say it is enough, every month is read, as before
        #expect(ChangeLog.readMonths(dir).months == both)
        #expect(ChangeLog.readMonths(dir, limit: 1).months == november)
    }

    @Test func whatDecidesALease() {
        let ids: Set<String> = ["R1.3"]
        #expect(!ClaimLease.decided(ids, by: []))
        #expect(ClaimLease.decided([], by: []))
        #expect(ClaimLease.decided(ids, by: [entry("2026-11-03T08:00:00Z", "claim", "R1.3")]))
        #expect(!ClaimLease.decided(ids, by: [entry("2026-11-03T08:00:00Z", "renew", "R1.3")]))
        #expect(ClaimLease.decided(ids, by: [entry("2026-11-03T08:00:00Z", "renew", "R1.3", ttl: "2h")]))
        #expect(!ClaimLease.decided(ids, by: [entry("2026-11-03T08:00:00Z", "renew", "R1.3", ttl: "soon")]))
        // newest first, as the log is read: the claim under the renewals decides
        #expect(ClaimLease.decided(ids, by: [entry("2026-11-05T08:00:00Z", "renew", "R1.3"), entry("2026-11-03T08:00:00Z", "redo claim", "R1.3")]))
        #expect(!ClaimLease.decided(ids, by: [entry("2026-11-03T08:00:00Z", "claim", "R1.1"), entry("2026-11-03T08:00:00Z", "edit", "R1.3")]))
    }

    @Test func thePlacesOfSomeItemsAreTheWholeLogsPlacesOfThem() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let whole = Live.places(dir)
        #expect(whole["R1.1"]?.place == ClaimPlace(pane: "worker", machine: "builder"))
        #expect(whole["R1.2"]?.place == ClaimPlace(pane: "helper", machine: "builder"))
        #expect(whole["R1.4"] == nil)   // claimed from no pane
        for some in [["R1.1", "R1.2", "R1.3", "R1.4"], ["R1.3"], ["R1.1"], ["R1.4"], []] as [Set<String>] {
            let found = Live.places(dir, of: some)
            #expect(Set(found.keys) == some.intersection(whole.keys), "\(some)")
            for id in some {
                #expect(found[id]?.claimant == whole[id]?.claimant && found[id]?.place == whole[id]?.place, "\(id) of \(some)")
            }
        }
        func months(_ ids: Set<String>) -> [String] {
            ChangeLog.readMonths(dir, containing: "\"\(ClaimPlace.paneField)\"", ops: ClaimPlace.starts,
                                 enough: { ClaimPlace.decided(ids, by: $0) }).months
        }
        #expect(months(["R1.3"]) == ["2026-11.jsonl"])
        #expect(months(["R1.3", "R1.1"]) == ["2026-11.jsonl", "2026-10.jsonl"])
    }

    // MARK: - What is asked for is what is decoded

    /// The log read the plain way, for comparison: every line decoded, one written twice read once,
    /// by time and then by place, newest first, month by month.
    private func plainly(_ dir: URL, id: String? = nil, since: String? = nil, limit: Int? = nil) throws -> [LogEntry] {
        let logDir = dir.appendingPathComponent(ChangeLog.folder)
        var all: [LogEntry] = []
        for name in try FileManager.default.contentsOfDirectory(atPath: logDir.path).filter({ $0.hasSuffix(".jsonl") }).sorted(by: >) {
            let text = try String(contentsOf: logDir.appendingPathComponent(name), encoding: .utf8)
            var seen = Set<String>()
            var month: [(LogEntry, Int)] = []
            for (place, line) in text.split(separator: "\n").enumerated() where seen.insert(String(line)).inserted {
                if let entry = try? JSONDecoder().decode(LogEntry.self, from: Data(line.utf8)) { month.append((entry, place)) }
            }
            all += month.sorted { ($0.0.time, $0.1) < ($1.0.time, $1.1) }.reversed().map(\.0)
        }
        let kept = all.filter { (id == nil || $0.ids.contains(id!)) && (since == nil || $0.time >= since!) }
        return limit.map { Array(kept.prefix($0)) } ?? kept
    }

    /// The plan of the tests above, and more that a reader has to get right: entries in one second,
    /// a line that is no entry, a line whose keys stand in another order, an ID inside another's text.
    private func busyPlan() throws -> URL {
        let dir = try plan()
        for e in [
            entry("2026-11-07T08:00:00Z", "edit", "R1.1", body: "first in its second"),
            entry("2026-11-07T08:00:00Z", "edit", "R1.2", body: "second in its second, and it names \"R1.1\" in its text"),
            entry("2026-11-07T08:00:00Z", "set_status", "R1.1"),
            entry("2026-11-08T08:00:00Z", "edit", "R1.10", body: "an ID that begins as another does"),
            entry("2026-12-01T00:00:00Z", "claim", "R1.1", ttl: "1h"),
            entry("2026-12-02T08:00:00Z", "edit", "R1.2", body: String(repeating: "long ", count: 3000)),
        ] { try ChangeLog.append(e, to: dir) }
        let november = ChangeLog.monthFile(dir, time: "2026-11-01T00:00:00Z")
        let handle = try FileHandle(forWritingTo: november)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // no entry at all, though it has a time; and an entry another writer wrote, its time first
        try handle.write(contentsOf: Data(#"{"time":"2026-11-09T08:00:00Z","op":"edit","ids":"not a list"}"#.utf8 + [0x0A]))
        try handle.write(contentsOf: Data((#"{"time":"2026-11-10T08:00:00Z","op":"edit","actor":"other","ids":["R1.2"],"changes":[{"id":"R1.2","field":"body","after":""#
            + String(repeating: "w", count: 400) + #""}]}"#).utf8 + [0x0A]))
        return dir
    }

    @Test func aLinesTimeIsToldFromItsBytes() throws {
        func time(_ line: String) -> String? { Array(line.utf8).withUnsafeBytes { ChangeLog.time(ofLine: $0) } }
        #expect(time(try written(entry("2026-11-06T07:00:00Z", "edit", "R1.3", body: String(repeating: "z", count: 3000)))) == "2026-11-06T07:00:00Z")
        #expect(time(try written(entry("2026-11-06T07:00:00Z", "edit", "R1.3", body: #"a body with {"time":"1999-01-01T00:00:00Z"} in it"#))) == "2026-11-06T07:00:00Z")
        #expect(time(#"{"time":"2026-11-10T08:00:00Z","note":""# + String(repeating: "y", count: 400) + #""}"#) == "2026-11-10T08:00:00Z")
        #expect(time(#"{"op":"edit"}"#) == nil)
    }

    @Test func aLimitASinceAndAnIDGiveWhatThePlainReadGives() throws {
        let dir = try busyPlan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let all = try plainly(dir)
        #expect(all.count == 19)
        #expect(ChangeLog.read(dir) == all)
        for limit in [1, 2, 3, 5, 8, 9, 10, 18, 19, 20, 500] {
            #expect(ChangeLog.read(dir, limit: limit) == (try plainly(dir, limit: limit)), "limit \(limit)")
        }
        let times = ["2026-10-01", "2026-10-04T08:00:00Z", "2026-11", "2026-11-03T12:00:00Z", "2026-11-03T12:00:01Z", "2026-11-07T08:00:00Z",
                     "2026-11-10T08:00:00Z", "2026-12", "2026-12-01T00:00:00Z", "2026-12-02T08:00:01Z", "2027-01-01", "2026", "0"]
        for since in times {
            #expect(ChangeLog.read(dir, since: since) == (try plainly(dir, since: since)), "since \(since)")
            for limit in [1, 4, 30] {
                #expect(ChangeLog.read(dir, since: since, limit: limit) == (try plainly(dir, since: since, limit: limit)), "since \(since) limit \(limit)")
            }
        }
        for id in ["R1.1", "R1.2", "R1.3", "R1.10", "R1", "R9.9", "an id with \"quotes\"", "a/b"] {
            #expect(ChangeLog.read(dir, id: id) == (try plainly(dir, id: id)), "id \(id)")
            #expect(ChangeLog.read(dir, id: id, limit: 2) == (try plainly(dir, id: id, limit: 2)), "id \(id) limit 2")
            #expect(ChangeLog.read(dir, id: id, since: "2026-11-07T08:00:00Z", limit: 3) == (try plainly(dir, id: id, since: "2026-11-07T08:00:00Z", limit: 3)), "id \(id) since")
        }
        // what the lines say, so the comparison is not two wrong answers agreeing
        #expect(ChangeLog.read(dir, limit: 3).map(\.time) == ["2026-12-02T08:00:00Z", "2026-12-01T00:00:00Z", "2026-11-10T08:00:00Z"])
        // within one second: the later in the file first
        #expect(ChangeLog.read(dir, since: "2026-11-07T08:00:00Z", limit: 7).suffix(3).map(\.op) == ["set_status", "edit", "edit"])
        #expect(ChangeLog.read(dir, id: "R1.1", since: "2026-11-07").map(\.op) == ["claim", "set_status", "edit"])
    }

    @Test func aMonthBeforeTheOneAskedFromIsNotOpened() throws {
        let dir = try busyPlan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let december = "2026-12.jsonl", november = "2026-11.jsonl", october = "2026-10.jsonl"
        #expect(ChangeLog.readMonths(dir).months == [december, november, october])
        #expect(ChangeLog.readMonths(dir, since: "2026-12-01T00:00:00Z").months == [december])
        #expect(ChangeLog.readMonths(dir, since: "2026-11-30T23:59:59Z").months == [december, november])
        #expect(ChangeLog.readMonths(dir, since: "2026-11").months == [december, november])
        #expect(ChangeLog.readMonths(dir, since: "2026-10-05").months == [december, november, october])
        #expect(ChangeLog.readMonths(dir, since: "2027-01-01").months.isEmpty)
        // a time too short to name a month skips nothing
        #expect(ChangeLog.readMonths(dir, since: "2026").months == [december, november, october])
        // with a limit, a month is opened only when the newer ones did not fill it
        #expect(ChangeLog.readMonths(dir, limit: 2).months == [december])
        #expect(ChangeLog.readMonths(dir, limit: 3).months == [december, november])
        #expect(ChangeLog.readMonths(dir, id: "R1.4", limit: 1).months == [december, november])
    }
}
