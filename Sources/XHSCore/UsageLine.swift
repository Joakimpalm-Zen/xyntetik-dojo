import Foundation

/// Budget fields for one live pane. A missing reading is distinct from an unmetered pane.
public struct UsageLine: Equatable, Sendable {
    public enum Tone: Int, Comparable, Sendable {
        case fine, unknown, low, out
        public static func < (a: Tone, b: Tone) -> Bool { a.rawValue < b.rawValue }
    }

    public struct Window: Equatable, Sendable {
        /// "5h" or "week".
        public let name: String
        /// "89%", "<1%", "out" or "?".
        public let amount: String
        /// How much is left, 0 to 1, for a meter; nil when it is not known.
        public let left: Double?
        public let tone: Tone
    }

    public let windows: [Window]
    /// When the window that matters most opens again, as the harness wrote it.
    public let reset: String?
    public let tone: Tone
    /// The same in a sentence, for a tooltip and for a reader that does not see colour.
    public let words: String

    /// Nil for a pane whose program has no such budget: pi and Deshi on a Runner, a shell, Runner itself.
    public static func of(_ kind: HarnessKind, _ usage: UsageBudget?) -> UsageLine? {
        guard [.claude, .codex, .agy].contains(kind) else { return nil }
        guard let usage else {
            return UsageLine(windows: [], reset: nil, tone: .unknown, words: "Usage unknown: the pane's status line shows no budget Dojo can read.")
        }
        func window(_ name: String, _ left: Int?, _ belowOne: Bool) -> Window {
            if belowOne { return Window(name: name, amount: "<1%", left: nil, tone: .low) }
            guard let left else { return Window(name: name, amount: "?", left: nil, tone: .unknown) }
            return Window(name: name, amount: left == 0 ? "out" : "\(left)%", left: Double(left) / 100, tone: left == 0 ? .out : left < 15 ? .low : .fine)
        }
        let five = window("5h", usage.fiveLeft, usage.fiveBelowOne), week = window("week", usage.weekLeft, usage.weekBelowOne)
        if usage.exhausted && five.tone != .out && week.tone != .out {
            return UsageLine(windows: [], reset: nil, tone: .out, words: usage.summary)
        }
        // Never suggest that a different window's reset will lift a limit.
        let reset: String?
        if week.tone == .out { reset = usage.weekReset }
        else if five.tone == .out { reset = usage.fiveReset }
        else if five.tone == .low { reset = usage.fiveReset ?? (week.tone == .low ? usage.weekReset : nil) }
        else { reset = week.tone == .low ? usage.weekReset : nil }
        let known = [five, week].map(\.tone).filter { $0 != .unknown }.max() ?? .unknown
        return UsageLine(windows: [five, week], reset: reset, tone: known, words: usage.summary)
    }
}
