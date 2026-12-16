import Testing
@testable import XHSCore

@Suite struct UsageLineTests {
    private func line(_ kind: HarnessKind, _ rows: [String], lines: [String] = []) throws -> UsageLine {
        let reading = UsageBudget.read(kind: kind, lines: lines, footer: rows)
        return try #require(UsageLine.of(kind, reading))
    }

    @Test func unknownAndUnmeteredAreDistinct() throws {
        for kind in [HarnessKind.pi, .deshi, .runner, .shell] {
            #expect(UsageLine.of(kind, nil) == nil)
        }
        let blank = try line(.claude, ["custom footer"])
        #expect(blank.tone == .unknown)
        #expect(blank.windows.isEmpty)
        let weekly = try line(.codex, ["model · Context 78% left · weekly 58% left"])
        #expect(weekly.windows.map(\.amount) == ["?", "58%"])
        #expect(weekly.windows.first?.left == nil)
    }

    @Test func lowAndEmptyHaveDifferentLabelsAndResetScope() throws {
        let small = try line(.agy, ["Usage: 5h <1% left, resets at 17:30 · week 14% left"])
        #expect(small.windows.map(\.amount) == ["<1%", "14%"])
        #expect(small.windows.map(\.tone) == [.low, .low])
        #expect(small.windows[0].left == nil)
        #expect(small.reset == "17:30")
        let weekly = try line(.claude, ["Usage: 5h 90% left, resets at 17:30 · week 8% left"])
        #expect(weekly.tone == .low)
        #expect(weekly.reset == nil)
        let out = try line(.codex, ["5h 0% left · weekly 37% left"])
        #expect(out.windows.map(\.amount) == ["out", "37%"])
        #expect(out.tone == .out)
    }

    @Test func limitWithoutFreshNumbersIsVisible() throws {
        let refused = try line(.codex, ["5h 80% left · weekly 37% left"],
                               lines: ["■ You've hit your usage limit.", "›"])
        #expect(refused.tone == .out)
        #expect(refused.windows.isEmpty)
        #expect(refused.words.contains("limit"))
    }

    @Test func weeklyFieldCanWrapAtTheDivider() throws {
        for rows in [["Usage: 5h 23% left ·", "week 50% left"],
                     ["Usage: 5h 23% left", "· week 50% left"]] {
            #expect(try line(.claude, rows).windows.map(\.amount) == ["23%", "50%"])
        }
        let other = try line(.claude, ["Usage: 5h 23% left", "week 50% left"])
        #expect(other.windows.last?.amount == "?")
    }
}
