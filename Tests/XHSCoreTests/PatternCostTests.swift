import Foundation
import Testing
@testable import XHSCore

/// A pattern is built once, not every time the line that uses it runs.
///
/// A pattern written where it is used, as a literal or as text handed to a matcher, is parsed and built
/// each time that line runs. The bus reads every agent pane's usage line once a second on the main
/// thread; with the patterns written inside that reader and its loops, four fifths of the reading was
/// building patterns (seen in a sample of the main thread: 32 of 40).
@Suite struct PatternCostTests {
    static let claudeFooter = ["Usage: 5h 71% left, resets at 13:00 · week 9% left | Ctx: 297k / 1000k | Model: Opus 5.5",
                               "⏵⏵ bypass permissions on (shift+tab to cycle) · ← 4 agents"]
    static let olderClaudeFooter = ["ctx 41% | wk 63% left (resets 2d4h)", "⏵⏵ bypass permissions on"]
    static let codexFooter = ["GPT-6.1-Sol high · ~/project · 5h 99% left · weekly 56% left", "? for shortcuts"]

    private static func seconds(_ work: () -> Void) -> TimeInterval {
        // This work is synchronous. Count only the time this thread ran, so
        // another test taking the CPU cannot turn a cheap read into a slow one.
        func now() -> TimeInterval {
            var time = timespec()
            precondition(clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time) == 0)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
        }
        let began = now()
        work()
        return now() - began
    }

    /// Reading a usage line costs less than building one of its patterns. Both are timed here, one after
    /// the other, so the comparison holds on a slow or busy machine: it is a ratio, not a number of
    /// milliseconds. With the patterns built at every read, one read built two or three of them and
    /// could not be cheaper than building one.
    @Test func readingAUsageLineCostsLessThanBuildingOneOfItsPatterns() throws {
        let rounds = 400
        // what is read is right, first
        #expect(UsageBudget.read(kind: .claude, lines: [], footer: Self.claudeFooter)?.fiveLeft == 71)
        #expect(UsageBudget.read(kind: .claude, lines: [], footer: Self.olderClaudeFooter)?.weekLeft == 63)
        #expect(UsageBudget.read(kind: .codex, lines: [], footer: Self.codexFooter)?.weekLeft == 56)
        let building = Self.seconds {
            for _ in 0..<rounds {
                _ = try? Regex(#"Usage: 5h (?:(<1|100|[1-9]?[0-9])% left|n/a)(?:, resets at (?:((?:[01][0-9]|2[0-3]):[0-5][0-9])|n/a))?"#)
            }
        }
        var slowest: TimeInterval = 0
        for (kind, footer) in [(HarnessKind.claude, Self.claudeFooter), (.claude, Self.olderClaudeFooter), (.codex, Self.codexFooter)] {
            slowest = max(slowest, Self.seconds {
                for _ in 0..<rounds { _ = UsageBudget.read(kind: kind, lines: [], footer: footer) }
            })
        }
        #expect(slowest < building,
                "\(rounds) reads of a usage line took \(Int(slowest * 1000)) ms; building one pattern \(rounds) times took \(Int(building * 1000)) ms")
        print("pattern cost: \(rounds) reads of a usage line \(String(format: "%.1f", slowest * 1000)) ms; one pattern built \(rounds) times "
              + "\(String(format: "%.1f", building * 1000)) ms")
    }

    /// Every pattern of the product is built once: wherever one is written, the line makes a constant
    /// of it that lives as long as the program (`static let`). A pattern written inside a function is
    /// built again at every call, and nothing about the line says how often it is called.
    ///
    /// What counts as writing a pattern: a pattern literal, text handed to the language's or the
    /// system's pattern type, and a string call that takes its argument as a pattern. One place is
    /// listed with its reason. A new one fails this test until it is a constant or is listed.
    @Test func everyPatternOfTheProductIsBuiltOnce() throws {
        let allowed: [String: (uses: Int, why: String)] = [
            "XHSCore/Redact.swift": (1, "the one line that builds each rule's pattern, run when the list of rules is made, which is once"),
        ]
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        // put together here so that this file does not hold what it looks for
        let texts = ["Regex" + "(", "NSRegular" + "Expression(", ".regular" + "Expression"]
        let open = "#" + "/", close = "/" + "#"
        var found: [String: [Int]] = [:]
        let walker = try #require(FileManager.default.enumerator(atPath: sources.path))
        for case let file as String in walker where file.hasSuffix(".swift") {
            let text = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                guard !trimmed.hasPrefix("//") else { continue }
                var literal = false
                if let from = line.range(of: open), line[from.upperBound...].contains(close) { literal = true }
                guard literal || texts.contains(where: line.contains) else { continue }
                // a constant that lives as long as the program, on this line or the one it continues
                let before = number > 0 ? text.components(separatedBy: "\n")[number - 1] : ""
                if line.contains("static let") || (before.contains("static let") && before.trimmingCharacters(in: .whitespaces).hasSuffix("=")) { continue }
                found[file, default: []].append(number + 1)
            }
        }
        for (file, lines) in found.sorted(by: { $0.key < $1.key }) {
            let may = allowed[file]?.uses ?? 0
            #expect(lines.count <= may, "\(file) writes a pattern at line \(lines.map(String.init).joined(separator: ", ")) that is built at every use; \(may) such line is listed for it. Make it a static let, or list it here with why it runs once.")
        }
        for (file, entry) in allowed {
            #expect(found[file]?.count == entry.uses, "\(file) is listed with \(entry.uses) such line (\(entry.why)) and has \(found[file]?.count ?? 0)")
        }
    }
}
