import Foundation

/// Only the usage fields the harness actually displayed. A remaining fraction
/// below one percent is neither an integer percentage nor an exhausted window.
public struct UsageBudget: Equatable, Sendable {
    public private(set) var fiveLeft: Int?
    public private(set) var weekLeft: Int?
    public private(set) var fiveReset: String?
    public private(set) var weekReset: String?
    public private(set) var fiveBelowOne = false
    public private(set) var weekBelowOne = false
    private var refused = false

    public var exhausted: Bool { refused || fiveLeft == 0 || weekLeft == 0 }
    public var low: Bool { exhausted || fiveBelowOne || weekBelowOne || (fiveLeft ?? 100) < 10 || (weekLeft ?? 100) < 10 }

    private func describe(_ window: String, _ amount: Int?, _ below: Bool, _ reset: String?) -> String? {
        guard let value = below ? "<1" : amount.map(String.init) else { return nil }
        let count = "\(window) \(value)% left"
        guard let reset else { return count }
        return count + (reset.contains(":") ? ", resets at " : ", resets in ") + reset
    }

    /// Only quote a reset for the depleted window. In particular a weekly
    /// limit is unaffected by the next five-hour reset.
    var limit: String {
        var parts = [String]()
        if fiveLeft == 0 { parts.append("5h" + (fiveReset.map { " until " + $0 } ?? ", reset unknown")) }
        if weekLeft == 0 {
            let when = weekReset.map { ($0.contains(":") ? " until " : ", resets in ") + $0 }
            parts.append("weekly" + (when ?? ", reset unknown"))
        }
        return parts.isEmpty ? "reset unknown" : parts.joined(separator: " · ")
    }

    public var summary: String {
        if refused && fiveLeft != 0 && weekLeft != 0 { return "usage limit reached, reset unknown" }
        return [describe("5h", fiveLeft, fiveBelowOne, fiveReset),
                describe("weekly", weekLeft, weekBelowOne, weekReset)].compactMap { $0 }.joined(separator: " · ")
    }

    var json: [String: Any] {
        var result: [String: Any] = ["summary": summary, "exhausted": exhausted, "low": low,
                                     "five_below_one": fiveBelowOne, "week_below_one": weekBelowOne]
        result["five_left"] = fiveLeft
        result["week_left"] = weekLeft
        result["five_reset"] = fiveReset
        result["week_reset"] = weekReset
        return result
    }

    /// The refusal can precede the next refresh of the meters. Restrict it
    /// to the current Codex response, never an old line in the transcript.
    private static func refusal(_ lines: [String]) -> Bool {
        guard let mark = lines.lastIndex(where: { $0.hasPrefix("›") }) else { return false }
        let above = lines[..<mark].reversed().lazy.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let response = above.drop(while: {
            $0.allSatisfy { $0 == "─" } || $0 == "  └ Tip: Paste an image with Ctrl+V to attach it to your next message."
        }).first
        return response == "■ You've hit your usage limit."
    }

    /// The patterns of the reader below, each built once. A pattern written where it is used is parsed
    /// and built again every time that line runs, and the bus reads every agent pane's usage line once a
    /// second on the main thread: written inside the reader and its loops, building them was four
    /// fifths of the reading. A pattern is not changed by being used, so one of each serves every read.
    private enum Pattern {
        nonisolated(unsafe) static let codexField = #/(5h|weekly) (100|[1-9]?[0-9])% left/#
        nonisolated(unsafe) static let fiveHours =
            #/Usage: 5h (?:(<1|100|[1-9]?[0-9])% left|n/a)(?:, resets at (?:((?:[01][0-9]|2[0-3]):[0-5][0-9])|n/a))?/#
        nonisolated(unsafe) static let week =
            #/week (<1|100|[1-9]?[0-9])% left(?: ↻((?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (?:[01][0-9]|2[0-3]):[0-5][0-9]))?/#
        nonisolated(unsafe) static let weekWithCountdown = #/wk (100|[1-9]?[0-9])% left \(resets ((?:[0-9]{1,2}[dhm]){1,3})\)/#
        nonisolated(unsafe) static let sevenDays =
            #/7d (100|[1-9]?[0-9])% left ↻((?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (?:[01][0-9]|2[0-3]):[0-5][0-9])/#
    }

    /// Read whole fields from the footer of a recognized composer. No screen
    /// text other than strictly formatted times and numbers leaves this reader.
    static func read(kind: HarnessKind, lines: [String], footer: [String]) -> UsageBudget? {
        var budget = UsageBudget()
        if kind == .codex { budget.refused = refusal(lines) }
        for (index, row) in footer.enumerated() {
            switch kind {
            case .codex:
                for field in row.components(separatedBy: " · ") {
                    guard let m = field.wholeMatch(of: Pattern.codexField) else { continue }
                    if m.1 == "5h" { budget.fiveLeft = Int(m.2) }
                    else { budget.weekLeft = Int(m.2) }
                }
            case .claude, .agy:
                if row.hasPrefix("Usage:") {
                    // The composer supplies at most four footer rows. Try each
                    // contiguous prefix so a separate hint cannot hide a valid
                    // reading. The context column always ends the usage fields.
                    var joined = ""
                    for part in footer[index...] {
                        let columns = part.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
                        if !joined.isEmpty, !joined.hasSuffix("↻"), !columns[0].trimmingCharacters(in: .whitespaces).hasPrefix(",") { joined += " " }
                        joined += columns[0].trimmingCharacters(in: .whitespaces)
                        let parts = joined.components(separatedBy: " · ")
                        if let m = parts[0].wholeMatch(of: Pattern.fiveHours) {
                            budget.fiveLeft = m.1.flatMap { Int($0) }
                            budget.fiveBelowOne = m.1 == "<1"
                            budget.fiveReset = m.2.map(String.init)
                            if parts.count == 2, let week = parts[1].wholeMatch(of: Pattern.week) {
                                budget.weekLeft = Int(week.1)
                                budget.weekBelowOne = week.1 == "<1"
                                budget.weekReset = week.2.map(String.init)
                            }
                        }
                        if columns.count > 1 { break }
                    }
                } else if kind == .claude {
                    for field in row.components(separatedBy: " | ") {
                        if let m = field.wholeMatch(of: Pattern.weekWithCountdown) {
                            budget.weekLeft = Int(m.1)
                            budget.weekReset = String(m.2)
                        }
                    }
                    for field in row.components(separatedBy: "  ") {
                        if let m = field.wholeMatch(of: Pattern.sevenDays) {
                            budget.weekLeft = Int(m.1)
                            budget.weekReset = String(m.2)
                        }
                    }
                }
            case .pi, .deshi, .runner, .shell: return nil
            }
        }
        guard budget.fiveLeft != nil || budget.weekLeft != nil || budget.fiveBelowOne ||
                budget.weekBelowOne || budget.refused else { return nil }
        return budget
    }
}

/// Resolve a displayed reset once. In particular a relative countdown that
/// stays on an idle screen must never slide forward at each bus tick.
struct UsageHold {
    private struct Window {
        var printed: String?
        var until: Date?

        mutating func update(zero: Bool, reset: String?, now: Date) {
            guard zero, let reset else { self = Window(); return }
            guard printed != reset else { return }
            printed = reset
            until = UsageHold.deadline(reset, now: now)
        }
    }

    /// Built once, as the reader's patterns are and for the same reason.
    nonisolated(unsafe) private static let countdownPart = #/([0-9]+)([dhm])/#

    private var five = Window()
    private var week = Window()

    mutating func update(_ usage: UsageBudget, now: Date, remote: Bool = false) {
        func clock(_ reset: String?) -> String? {
            remote && reset?.contains(":") == true ? nil : reset
        }
        five.update(zero: usage.fiveLeft == 0, reset: clock(usage.fiveReset), now: now)
        week.update(zero: usage.weekLeft == 0, reset: clock(usage.weekReset), now: now)
    }

    func active(at date: Date) -> Bool {
        (five.until ?? .distantPast) > date || (week.until ?? .distantPast) > date
    }

    /// The status lines have no time zone. Interpret wall times on the
    /// local calendar, including the rollover through midnight.
    private static func deadline(_ reset: String, now: Date) -> Date? {
        if !reset.contains(":") {
            var seconds = 0
            for part in reset.matches(of: UsageHold.countdownPart) {
                guard let count = Int(part.1), count <= 604800 else { return nil }
                seconds += count * (part.2 == "d" ? 86400 : part.2 == "h" ? 3600 : 60)
            }
            return seconds <= 7 * 86400 ? now.addingTimeInterval(TimeInterval(seconds)) : nil
        }
        let fields = reset.split(separator: " ")
        guard let time = fields.last else { return nil }
        let parts = time.split(separator: ":")
        guard parts.count == 2, let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        let calendar = Calendar(identifier: .gregorian)
        var match = DateComponents(hour: hour, minute: minute, second: 0)
        if fields.count == 2 {
            let days = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            guard let day = days.firstIndex(of: String(fields[0])) else { return nil }
            match.weekday = day + 1
        }
        // Already in the printed minute means the hold has ended. A
        // five-hour reset further away than five hours is a stale clock.
        guard let date = calendar.nextDate(after: now.addingTimeInterval(-60), matching: match, matchingPolicy: .nextTime),
              date.timeIntervalSince(now) <= (match.weekday == nil ? 5 : 6 * 24 + 23) * 3600 else { return nil }
        return date
    }
}
