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

    /// Read whole fields from the footer of a recognized composer. No screen
    /// text other than strictly formatted times and numbers leaves this reader.
    static func read(kind: HarnessKind, lines: [String], footer: [String]) -> UsageBudget? {
        var budget = UsageBudget()
        if kind == .codex { budget.refused = refusal(lines) }
        for row in footer {
            switch kind {
            case .codex:
                for field in row.components(separatedBy: " · ") {
                    guard let m = field.wholeMatch(of: #/(5h|weekly) (100|[1-9]?[0-9])% left/#) else { continue }
                    if m.1 == "5h" { budget.fiveLeft = Int(m.2) }
                    else { budget.weekLeft = Int(m.2) }
                }
            case .claude, .agy:
                let fields = row.components(separatedBy: " | ")
                if let usage = fields.first, usage.hasPrefix("Usage: 5h ") {
                    let parts = usage.components(separatedBy: " · ")
                    let five = #/Usage: 5h (?:(<1|100|[1-9]?[0-9])% left|n/a)(?:, resets at (?:((?:[01][0-9]|2[0-3]):[0-5][0-9])|n/a))?/#
                    guard let m = parts[0].wholeMatch(of: five) else { continue }
                    budget.fiveLeft = m.1.flatMap { Int($0) }
                    budget.fiveBelowOne = m.1 == "<1"
                    budget.fiveReset = m.2.map(String.init)
                    if parts.count == 2, let week = parts[1].wholeMatch(of: #/week (<1|100|[1-9]?[0-9])% left/#) {
                        budget.weekLeft = Int(week.1)
                        budget.weekBelowOne = week.1 == "<1"
                    }
                } else if kind == .claude {
                    for field in fields {
                        if let m = field.wholeMatch(of: #/wk (100|[1-9]?[0-9])% left \(resets ((?:[0-9]{1,2}[dhm]){1,3})\)/#) {
                            budget.weekLeft = Int(m.1)
                            budget.weekReset = String(m.2)
                        }
                    }
                    for field in row.components(separatedBy: "  ") {
                        if let m = field.wholeMatch(of: #/7d (100|[1-9]?[0-9])% left ↻((?:Mon|Tue|Wed|Thu|Fri|Sat|Sun) (?:[01][0-9]|2[0-3]):[0-5][0-9])/#) {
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
