import Foundation

/// What others changed, read from the change log, for an agent that would otherwise not notice.
/// The log stays the record: nothing here writes the plan. A lost line costs one listed change.
public struct ChangeRow: Equatable, Sendable {
    public var time: String
    public var actor: String
    public var op: String
    public var id: String
    /// The fields that made the row, as logged.
    public var changes: [FieldChange]
    /// What changed, in words: `hold removed`, `status: open to done`.
    public var text: String

    public var byOwner: Bool { actor == Actor.app }

    /// `11-10 20:55 owner W3 hold removed`, with a star in front when the owner made it.
    public var line: String {
        "\(byOwner ? "*" : " ") \(Changes.shortTime(time)) \(actor) \(id) \(text)"
    }
}

public enum Changes {
    /// The fields an agent has to notice: they change what it may work, or what the owner said.
    /// A body edit (a note) is left out unless all are asked for.
    public static let listed: Set<String> = [
        "status", "status_note", "evidence", "hold", "hold_until", "owner_decision", "owner_options",
        "owner_action", "owner_problem", "owner_discuss", "claimed_by", "title", "parent", "rank", "reviewed",
        "priority",
    ]

    /// What the log carries beyond the files. Never a change anyone made to an item.
    static let logOnly: Set<String> = [ClaimLease.ttlField, ClaimPlace.paneField, ClaimPlace.machineField]

    /// How far back a cursor looks again for a line that synced in late with an older time.
    public static let lateWindow = 48 * 3600
    /// What a first look lists.
    public static let firstLook = 24 * 3600

    /// One row per item per entry, newest first, leaving out the asker's own changes. Entries of one
    /// second keep the order given, so give them newest first, as ChangeLog.read does.
    public static func rows(_ entries: [LogEntry], excluding asker: String? = nil, all: Bool = false) -> [ChangeRow] {
        var rows: [ChangeRow] = []
        // Newest first, and lines of one second in the log's own order, newest first: a stable sort.
        let ordered = entries.enumerated().sorted { $0.element.time != $1.element.time ? $0.element.time > $1.element.time : $0.offset < $1.offset }
        for entry in ordered.map(\.element) where entry.actor != asker {
            for id in entry.ids {
                let mine = entry.changes.filter { $0.id == id && !logOnly.contains($0.field) }
                let created = entry.op.hasPrefix("create") || entry.op == "revive"
                let kept = all || created ? mine : mine.filter { listed.contains($0.field) }
                guard !kept.isEmpty else { continue }
                rows.append(ChangeRow(time: entry.time, actor: entry.actor, op: entry.op, id: id, changes: kept,
                                      text: words(entry.op, kept, answer: answer(mine))))
            }
        }
        return rows
    }

    /// The owner's rows first, each group newest first: what a session start should read before the rest.
    public static func ownerFirst(_ rows: [ChangeRow]) -> [ChangeRow] {
        rows.filter(\.byOwner) + rows.filter { !$0.byOwner }
    }

    static func words(_ op: String, _ changes: [FieldChange], answer: String? = nil) -> String {
        func field(_ name: String) -> FieldChange? { changes.first { $0.field == name } }
        func text(_ value: LogValue?) -> String? {
            guard let value else { return nil }
            switch value {
            case .text(let text): return text
            case .list(let words): return words.joined(separator: ", ")
            }
        }
        if op.hasPrefix("create") || op == "revive" {
            return (op == "revive" ? "revived: " : "new: ") + Prime.cut(text(field("title")?.after) ?? "", 80)
        }
        var parts: [String] = []
        let fields = Set(changes.map(\.field))
        // What matters most first: a close before its proof, before the claim it ended.
        let order = ["status", "evidence", "status_note", "hold", "hold_until", "owner_decision", "owner_options", "owner_discuss",
                     "owner_action", "owner_problem", "claimed_by", "title", "parent", "rank", "priority", "reviewed"]
        let ranked = changes.sorted { (order.firstIndex(of: $0.field) ?? order.count) < (order.firstIndex(of: $1.field) ?? order.count) }
        for change in ranked {
            let before = text(change.before).map { Prime.cut($0, 80) }
            let after = text(change.after).map { Prime.cut($0, 80) }
            switch change.field {
            case "hold":
                parts.append(after.map { before == nil ? "held: \($0)" : "hold: \($0)" } ?? "hold removed")
            case "owner_decision":
                if op == "answer" {
                    parts.append("the owner answered" + (answer.map { ": \($0)" } ?? ""))
                } else {
                    parts.append(after.map { "asks the owner: \($0)" } ?? "owner question cleared")
                }
            case "owner_options":
                if !fields.contains("owner_decision") { parts.append("answers offered: \(after ?? "none")") }
            case "owner_action":
                if op == "confirm_action" {
                    parts.append("the owner did it: \(before ?? "")")
                } else if op != "report_problem" {
                    parts.append(after.map { "asks the owner to: \($0)" } ?? "owner action cleared")
                }
            case "owner_problem":
                parts.append(after.map { "the owner reports a problem: \($0)" } ?? "owner problem cleared")
            case "owner_discuss":
                if !fields.contains("owner_decision") {
                    parts.append(after.map { "the owner wants to talk it through: \($0)" } ?? "discussion cleared")
                }
            case "claimed_by":
                switch (before, after) {
                case (nil, let holder?): parts.append("claimed by \(holder)")
                case (let holder?, nil): parts.append("released (was \(holder))")
                case (let old?, let holder?): parts.append("claimed by \(holder) (was \(old))")
                default: break
                }
            case "title":
                parts.append("retitled: \(after ?? "")")
            case "parent":
                parts.append("moved under \(after ?? "the top")")
            case "rank":
                if !fields.contains("parent") { parts.append("reordered") }
            case "reviewed":
                parts.append(after == "true" ? "reviewed" : "marked not reviewed")
            case "priority":
                switch (before, after) {
                case (nil, _?): parts.append("put in the priority queue")
                case (_?, nil): parts.append("taken out of the priority queue")
                default: parts.append("moved in the priority queue")
                }
            case "status_note":
                if let after { parts.append("note: \(after)") }
            case "body":
                parts.append("body edited")
            default:
                parts.append(Prime.cut(ChangeLog.describe(change), 120))
            }
        }
        return parts.isEmpty ? op : parts.joined(separator: "; ")
    }

    /// The answer the owner chose, from the paragraph `answerDecision` adds to the body.
    static func answer(_ changes: [FieldChange]) -> String? {
        guard case .text(let body)? = changes.first(where: { $0.field == "body" })?.after else { return nil }
        guard let paragraph = body.components(separatedBy: "\n\n").last(where: { $0.hasPrefix("Owner's answer, ") }),
              let colon = paragraph.range(of: ": ") else { return nil }
        var answer = String(paragraph[colon.upperBound...])
        if let asked = answer.range(of: " (asked: ", options: .backwards) { answer = String(answer[..<asked.lowerBound]) }
        return Prime.cut(answer, 80)
    }

    /// `11-10 20:55` from a log time.
    public static func shortTime(_ time: String) -> String {
        let flat = time.replacingOccurrences(of: "T", with: " ").replacingOccurrences(of: "Z", with: "")
        return String(flat.dropFirst(5).prefix(11))
    }

    /// A log time `seconds` before another, or the time itself when it does not parse.
    static func time(_ time: String, minus seconds: Int) -> String {
        let format = ISO8601DateFormatter()
        guard let date = format.date(from: time) else { return time }
        return format.string(from: date.addingTimeInterval(-Double(seconds)))
    }

    /// `--since`: `2h`, `30m`, `2d`, or a log time or day such as 2026-11-05 or 2026-11-05T13:00Z. Nil for anything else.
    public static func since(_ text: String, now: Date = Date()) -> String? {
        if let seconds = ClaimLease.seconds(text) {
            return ISO8601DateFormatter().string(from: now.addingTimeInterval(-Double(seconds)))
        }
        let shape = #"^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2})?Z?)?$"#
        return text.range(of: shape, options: .regularExpression) != nil ? text : nil
    }
}

/// Where each agent last looked at each plan: `changes/<agent>` in the config folder, as the owner's
/// last look is, so a look never writes the plan and never makes a sync conflict. It keeps the newest
/// time it has read and the hashes of the lines read in the window before it, so a line that comes in
/// late from another machine, with an older time, is listed once, and no line is listed twice.
public struct ChangeCursor: Codable, Equatable, Sendable {
    public var floor: String
    public var seen: [String]

    /// What this agent has not seen yet, and the cursor moved past it. On a first look: the last day.
    public static func look(_ plan: URL, agent: String, config: BockaConfig, now: Date = Date(),
                            all: Bool = false) -> (rows: [ChangeRow], from: String) {
        let nowText = ISO8601DateFormatter().string(from: now)
        let cursor = config.cursor(agent, at: plan)
        // A first look lists the last day, and reads the window before it too, so what it did not list
        // counts as seen and never turns up on the second look.
        let window = Changes.time(cursor?.floor ?? nowText, minus: Changes.lateWindow)
        let listFrom = cursor == nil ? Changes.time(nowText, minus: Changes.firstLook) : window
        let seen = Set(cursor?.seen ?? [])
        let entries = ChangeLog.read(plan, since: window)
        let fresh = entries.filter { $0.time >= listFrom && !seen.contains(hash($0)) }
        // Never back: a clock behind another machine's must not make the window take old lines again.
        let floor = ([nowText] + [cursor?.floor].compactMap { $0 } + entries.map(\.time)).max() ?? nowText
        let keep = Changes.time(floor, minus: Changes.lateWindow)
        let moved = ChangeCursor(floor: floor, seen: entries.filter { $0.time >= keep }.map(hash))
        // A cursor that cannot be kept lists the same lines again next time: better than missing them.
        try? config.setCursor(moved, agent, at: plan)
        return (Changes.rows(fresh, excluding: agent, all: all), cursor?.floor ?? listFrom)
    }

    /// A line's identity: FNV-1a over its JSON with sorted keys. Two lines of one log never collide in practice.
    static func hash(_ entry: LogEntry) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = (try? encoder.encode(entry)) ?? Data()
        var value: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in bytes {
            value ^= UInt64(byte)
            value = value &* 0x100_0000_01b3
        }
        return String(value, radix: 16)
    }
}

/// The Dojo pane a claim was made from, logged with the claim as its TTL is, so a nudge can find
/// the session that holds an item. A pane name means something only to the Dojo on the machine that
/// gave it, so the machine goes with it. The plan's items never carry it.
public struct ClaimPlace: Codable, Equatable, Sendable {
    public static let paneField = "claim_pane"
    public static let machineField = "claim_machine"
    static let starts: Set<String> = ["claim", "renew", "redo claim", "undo release"]

    /// The log lines that say who claimed these items and from where, without decoding any line but
    /// a claim's or a renewal's, and without opening a month older than the ones that decide it.
    public static func lines(in dir: URL, of ids: Set<String>) -> [LogEntry] {
        ids.isEmpty ? [] : ChangeLog.read(dir, ops: starts, enough: { decided(ids, by: $0) })
    }

    /// Whether these entries, the newest part of what `read` is given, already decide who claimed
    /// every one of `ids` and from where, so that no older line could change it: a claim that names
    /// its claimant starts over, and everything after it follows from it.
    static func decided(_ ids: Set<String>, by entries: [LogEntry]) -> Bool {
        var decided = Set<String>()
        for entry in entries where entry.op == "claim" {
            for id in entry.ids where ids.contains(id) {
                if case .text? = entry.changes.first(where: { $0.id == id && $0.field == "claimed_by" })?.after { decided.insert(id) }
            }
        }
        return decided == ids
    }

    public var pane: String
    public var machine: String

    public init(pane: String, machine: String) {
        self.pane = pane
        self.machine = machine
    }

    var logged: [String: String] { [Self.paneField: pane, Self.machineField: machine] }

    /// Who claimed each item last, and from where when the log says. Entries in any order: time decides.
    /// A pane counts only for a claim made under the pane's own name: a coordinator that claims for
    /// another worker from its own pane (`--as helper`) does not do that work there. Lines logged before
    /// the CLI kept to this rule are read by it too.
    public static func read(_ entries: [LogEntry]) -> [String: (claimant: String, place: ClaimPlace?)] {
        var found: [String: (claimant: String, place: ClaimPlace?)] = [:]
        for entry in entries.sorted(by: { $0.time < $1.time }) where starts.contains(entry.op) {
            for id in entry.ids {
                func value(_ field: String) -> String? {
                    guard case .text(let text)? = entry.changes.first(where: { $0.id == id && $0.field == field })?.after else { return nil }
                    return text
                }
                let claimant = value("claimed_by") ?? found[id]?.claimant ?? entry.actor
                let given = value(paneField).flatMap { pane in value(machineField).map { ClaimPlace(pane: pane, machine: $0) } }
                    .flatMap { $0.pane == claimant ? $0 : nil }
                // An undo or redo brings back the claim as it was, from where it was.
                let kept = entry.op == "claim" ? nil : found[id]?.place
                found[id] = (claimant, given ?? kept)
            }
        }
        return found
    }
}

/// One line for one pane.
public struct PushMessage: Equatable, Sendable {
    public var pane: String
    public var text: String
}

/// When the owner changes items in the app, one line per change to the session that should act on
/// it: the item's claim holder when its claim was made from a Dojo pane on this machine, else the
/// coordinator set for the plan on this machine. Nobody to tell, nothing sent.
public enum Push {
    /// Lines per pane per batch. Past it, one line says how many more and where to read them.
    public static let perPane = 8

    /// The same, with the plan's log asked for what these changes need and no more: the lines that
    /// say who claimed the changed items and from where. Whoever tells panes after a change uses this
    /// one, since it runs after every change the owner makes.
    public static func messages(_ entries: [LogEntry], plan: URL, store: Store, machine: String,
                                coordinator: String?) -> [PushMessage] {
        messages(entries, log: ClaimPlace.lines(in: plan, of: Set(entries.flatMap(\.ids))), store: store, machine: machine,
                 coordinator: coordinator)
    }

    public static func messages(_ entries: [LogEntry], log: [LogEntry], store: Store, machine: String,
                                coordinator: String?) -> [PushMessage] {
        let places = ClaimPlace.read(log + entries)
        // Who held each item when the owner changed it: the holder now, walked back through the batch.
        // A change that takes a claim away goes to the one who had it.
        var holder: [String: String?] = [:]
        var targets: [(row: ChangeRow, claimant: String?)] = []
        // `entries` come oldest first, as written; rows want the newest first.
        for row in Changes.rows(entries.filter { $0.actor == Actor.app }.reversed()) {
            let after = holder[row.id] ?? store.item(row.id)?.claimedBy
            var at = after
            if let change = row.changes.first(where: { $0.field == "claimed_by" }) {
                if case .text(let before)? = change.before { at = before } else { at = nil }
                holder[row.id] = .some(at)
                if at == nil { at = after }
            }
            targets.append((row, at))
        }
        var byPane: [(pane: String, rows: [ChangeRow])] = []
        for (row, claimant) in targets.reversed() {
            var pane = coordinator
            if let claimant, claimant != Actor.app, let found = places[row.id], found.claimant == claimant,
               let place = found.place, place.machine == machine, !place.pane.isEmpty {
                pane = place.pane
            }
            guard let pane, !pane.isEmpty else { continue }
            if let index = byPane.firstIndex(where: { $0.pane == pane }) {
                byPane[index].rows.append(row)
            } else {
                byPane.append((pane, [row]))
            }
        }
        var messages: [PushMessage] = []
        for (pane, rows) in byPane {
            for row in rows.prefix(perPane) {
                messages.append(PushMessage(pane: pane, text: "the owner changed \(row.id) in Bocka: \(row.text) (bocka show \(row.id))"))
            }
            if rows.count > perPane {
                messages.append(PushMessage(pane: pane, text: "the owner made \(rows.count - perPane) more changes in Bocka: bocka changes"))
            }
        }
        return messages
    }
}

/// How a push reaches a pane. The app's is `DojoSend`; a test's records.
public protocol PushTransport: AnyObject {
    func send(_ messages: [PushMessage])
}

/// Hands each line to Dojo's own command, `dojo send <pane> -`, off the main thread. Outside a pane
/// that command needs Dojo's route for tools outside Dojo, which names the sender itself; until
/// that exists the command refuses at once and the line is dropped. Bocka never needs Dojo: no command,
/// no Dojo running, a refusal or a hang (cut off after a few seconds) each end the same way, silently.
public final class DojoSend: PushTransport, @unchecked Sendable {
    public let executable: URL
    private let queue = DispatchQueue(label: "bocka.push")
    private let timeout: Double

    /// `~/.dojo/bin/dojo`, where `dojo install` links it; BOCKA_DOJO moves it for a test.
    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> DojoSend {
        if let path = environment["BOCKA_DOJO"], !path.isEmpty { return DojoSend(executable: URL(fileURLWithPath: path)) }
        return DojoSend(executable: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dojo/bin/dojo"))
    }

    private let environment: [String: String]

    public init(executable: URL, timeout: Double = 3, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.executable = executable
        self.timeout = timeout
        self.environment = environment
    }

    public func send(_ messages: [PushMessage]) {
        guard !messages.isEmpty else { return }
        queue.async { [self] in
            for message in messages { _ = deliver(message) }
        }
    }

    /// Waits until every line handed over so far has been tried. For tests.
    public func drain() {
        queue.sync {}
    }

    /// True when Dojo's command took the line.
    @discardableResult
    public func deliver(_ message: PushMessage) -> Bool {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return false }
        // The line goes in as a file, not a pipe: a command that exits without reading cannot raise SIGPIPE here.
        let text = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-push-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: text) }
        guard (try? Data((message.text + "\n").utf8).write(to: text)) != nil,
              let input = FileHandle(forReadingAtPath: text.path) else { return false }
        defer { try? input.close() }
        let process = Process(), done = DispatchSemaphore(value: 0)
        process.executableURL = executable
        process.arguments = ["send", message.pane, "-"]
        // A pane's own token would send as that pane: an app started from a pane must not speak for it.
        var environment = environment
        environment["DOJO_TOKEN"] = nil
        environment["DOJO_PANE"] = nil
        process.environment = environment
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return false }
        guard done.wait(timeout: .now() + timeout) == .success else {
            process.terminate()
            return false
        }
        return process.terminationStatus == 0
    }
}
