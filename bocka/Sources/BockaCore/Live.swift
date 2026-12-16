#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// The live link with Dojo, from Bocka's side. Bocka reads what Dojo publishes and Dojo never
/// needs Bocka: a claim made in a Dojo pane labels that pane (`dojo label`), and the window's In progress
/// shows each claim's pane as Dojo sees it now (`~/.dojo/live.json`). Without Dojo, nothing shows.
public enum Live {
    /// Dojo's limit for a label.
    public static let labelLength = 40
    /// A pane idle this long while it holds a claim is flagged, as Dojo flags it.
    public static let idleFlag: TimeInterval = 600

    /// A pane's label for the items it holds, in the order given: `W3, M2`, or `W3, M2 +3` when the
    /// rest would not fit. Empty when it holds none, which clears the label.
    public static func label(_ ids: [String]) -> String {
        var shown: [String] = []
        for (index, id) in ids.enumerated() {
            let rest = ids.count - index - 1
            let next = (shown + [id]).joined(separator: ", ") + (rest > 0 ? " +\(rest)" : "")
            if next.count > labelLength { break }
            shown.append(id)
        }
        let more = ids.count - shown.count
        return shown.joined(separator: ", ") + (more > 0 ? (shown.isEmpty ? "+\(more)" : " +\(more)") : "")
    }

    /// The items claimed from this pane on this machine that are still held by whoever claimed them there.
    public static func claims(from place: ClaimPlace, store: Store, places: [String: (claimant: String, place: ClaimPlace?)]) -> [String] {
        store.claims().filter { item in
            guard let found = places[item.id] else { return false }
            return found.claimant == item.claimedBy && found.place == place
        }.map(\.id)
    }

    /// Where each item was claimed, from the few log lines that carry a pane.
    public static func places(_ dir: URL) -> [String: (claimant: String, place: ClaimPlace?)] {
        ClaimPlace.read(ChangeLog.read(dir, containing: "\"\(ClaimPlace.paneField)\"", ops: ClaimPlace.starts))
    }

    /// The same for these items alone, without opening a month of the log older than the ones that
    /// decide them. What a reader of the present claims asks for.
    public static func places(_ dir: URL, of ids: Set<String>) -> [String: (claimant: String, place: ClaimPlace?)] {
        guard !ids.isEmpty else { return [:] }
        let lines = ChangeLog.read(dir, containing: "\"\(ClaimPlace.paneField)\"", ops: ClaimPlace.starts,
                                   enough: { ClaimPlace.decided(ids, by: $0) })
        return ClaimPlace.read(lines).filter { ids.contains($0.key) }
    }
}

/// Checklist progress reported by a Deshi pane via Dojo's `live.json`.
public struct LiveProgress: Equatable, Sendable {
    public var done: Int
    public var total: Int
    public var active: String?

    public init(done: Int, total: Int, active: String? = nil) {
        let safeTotal = max(0, total)
        self.done = min(max(0, done), safeTotal)
        self.total = safeTotal
        let trimmed = active?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.active = (trimmed?.isEmpty == false) ? trimmed : nil
    }

    /// Compact summary shown on claim rows: `2/4 · active task` or `2/4`.
    public var summary: String {
        guard let active, !active.isEmpty else { return "\(done)/\(total)" }
        let shown = active.count > 48 ? String(active.prefix(47)) + "\u{2026}" : active
        return "\(done)/\(total) \u{00B7} \(shown)"
    }

    public var json: [String: Any] {
        var out: [String: Any] = ["done": done, "total": total]
        if let active { out["active"] = active }
        return out
    }

    private static func jsonInt(_ raw: Any?) -> Int? {
        guard let raw, type(of: raw) != Bool.self else { return nil }
        if let n = raw as? NSNumber {
            #if canImport(Darwin)
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            #endif
            return n.intValue
        }
        return raw as? Int
    }

    static func parse(_ raw: Any?) -> LiveProgress? {
        guard let dict = raw as? [String: Any],
              let total = jsonInt(dict["total"]),
              let done = jsonInt(dict["done"]),
              total > 0 else { return nil }
        return LiveProgress(done: done, total: total, active: dict["active"] as? String)
    }
}

/// One pane as Dojo's `live.json` lists it.
public struct LivePane: Equatable, Sendable {
    public var name: String
    public var state: String
    public var since: Date?
    public var label: String
    public var progress: LiveProgress?

    public init(name: String, state: String, since: Date?, label: String, progress: LiveProgress? = nil) {
        self.name = name
        self.state = state
        self.since = since
        self.label = label
        self.progress = progress
    }

    /// `~/.dojo/live.json`; DOJO_HOME is not a thing, so a test passes its own file.
    public static var standardFile: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dojo/live.json")
    }

    /// The panes, or nil when Dojo is not running: no file, a file that does not parse, or one whose
    /// writer has gone (a crash leaves the file behind).
    public static func read(_ url: URL, alive: (Int32) -> Bool = LivePane.isRunning) -> [LivePane]? {
        guard let data = FileManager.default.contents(atPath: url.path),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let pid = (object["pid"] as? NSNumber)?.int32Value, alive(pid),
              let list = object["panes"] as? [[String: Any]] else { return nil }
        let format = ISO8601DateFormatter()
        return list.compactMap { pane in
            guard let name = pane["name"] as? String, let state = pane["state"] as? String else { return nil }
            return LivePane(name: name, state: state, since: (pane["since"] as? String).flatMap(format.date(from:)),
                            label: pane["label"] as? String ?? "", progress: LiveProgress.parse(pane["progress"]))
        }
    }

    public static func isRunning(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }
}

/// What In progress says of a claim's pane.
public struct LiveStatus: Equatable, Sendable {
    public var pane: String
    /// The pane's state, nil when Dojo runs and the pane is not open.
    public var state: String?
    public var text: String
    /// It may have stopped with the item in hand: idle ten minutes or more, exited, or closed.
    public var flagged: Bool
    /// Active Deshi checklist progress for the claim's pane, when reported by Dojo.
    public var progress: LiveProgress?

    public init(pane: String, state: String?, text: String, flagged: Bool, progress: LiveProgress? = nil) {
        self.pane = pane
        self.state = state
        self.text = text
        self.flagged = flagged
        self.progress = progress
    }

    /// Nil when there is nothing to say: no Dojo, or the claim was not made in a pane on this machine.
    /// Pass `claims` (all currently claimed items in the store) so checklist progress is shown only
    /// when the pane unambiguously holds a single active claim.
    public static func of(_ item: Item, places: [String: (claimant: String, place: ClaimPlace?)], panes: [LivePane]?,
                          machine: String?, now: Date = Date(), claims: [Item]? = nil) -> LiveStatus? {
        guard let panes, let machine, let holder = item.claimedBy, let found = places[item.id],
              found.claimant == holder, let place = found.place, place.machine == machine else { return nil }
        guard let pane = panes.first(where: { $0.name == place.pane }) else {
            return LiveStatus(pane: place.pane, state: nil, text: "\(place.pane) is not open in Dojo", flagged: true)
        }
        let name = pane.name
        let candidateCount: Int
        if let claims {
            candidateCount = claims.filter { other in
                guard let otherHolder = other.claimedBy, otherHolder == holder,
                      let otherFound = places[other.id], otherFound.claimant == otherHolder,
                      let otherPlace = otherFound.place else { return false }
                return otherPlace == place
            }.count
        } else {
            candidateCount = places.values.filter { entry in
                entry.claimant == holder && entry.place == place
            }.count
        }
        let progress = (pane.state == "exited" || candidateCount != 1) ? nil : pane.progress
        let suffix = progress.map { " \u{00B7} \($0.summary)" } ?? ""
        switch pane.state {
        case "idle":
            let idle = pane.since.map { now.timeIntervalSince($0) } ?? 0
            return idle >= Live.idleFlag
                ? LiveStatus(pane: name, state: pane.state, text: "in \(name), idle \(LiveStatus.minutes(idle))\(suffix)", flagged: true, progress: progress)
                : LiveStatus(pane: name, state: pane.state, text: "in \(name), idle\(suffix)", flagged: false, progress: progress)
        case "running": return LiveStatus(pane: name, state: pane.state, text: "in \(name), working\(suffix)", flagged: false, progress: progress)
        case "prompt": return LiveStatus(pane: name, state: pane.state, text: "in \(name), at a permission prompt\(suffix)", flagged: false, progress: progress)
        case "starting": return LiveStatus(pane: name, state: pane.state, text: "in \(name), starting\(suffix)", flagged: false, progress: progress)
        case "exited": return LiveStatus(pane: name, state: pane.state, text: "\(name) has exited", flagged: true)
        default: return LiveStatus(pane: name, state: pane.state, text: "in \(name), \(pane.state)\(suffix)", flagged: false, progress: progress)
        }
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }
}

/// Sets this pane's label through Dojo's own command. Inside a Dojo pane only; a second at most, and any
/// failure (no Dojo, an older Dojo without labels) is silent: a claim never waits on this.
public enum DojoLabel {
    @discardableResult
    public static func set(_ text: String, executable: String = "/usr/bin/env", timeout: Double = 1) -> Bool {
        let process = Process(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = (executable == "/usr/bin/env" ? ["dojo"] : []) + ["label"] + (text.isEmpty ? [] : [text])
        // Newer Dojo uses this call to refresh open claims and preserves
        // the pane's note. Keep the arguments intact for earlier versions.
        process.environment = ProcessInfo.processInfo.environment.merging(["DOJO_LABEL_SOURCE": "bocka"]) { _, new in new }
        process.standardInput = FileHandle.nullDevice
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
