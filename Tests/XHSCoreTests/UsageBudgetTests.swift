import Foundation
import Testing
@testable import XHSCore

@MainActor @Suite struct UsageBudgetTests {
    typealias Rig = PromptHookLostTests.Rig

    // Status lines read from local Claude Code 2.1.348 and Codex 0.177.4.
    // The remote Claude Code build did not print its version.
    let local = "  Fable 5.2 high | ctx 71% (712k/1000k) | wk 91% left (resets 6d1h)"
    let remote = "   ctx 87% 349k/1M  Opus 5.5  effort high · think  7d 92% left ↻Tue 00:00  base  ~ "
    let codex = "  GPT-6.3-Astra high · ~/work · Context 78% left · weekly 58% left"

    func usage(_ kind: HarnessKind, _ screen: String) -> [String: Any]? {
        let r = Rig(kind: kind)
        r.io.screen = screen
        let result = r.bus.handle(path: "/state", token: r.sender, body: body(["pane": "worker"]))
        return json(result.body)["usage"] as? [String: Any]
    }

    @Test func recordedFootersKeepContextSeparateFromUsage() {
        for (line, percent, reset) in [(local, 91, "6d1h"), (remote, 92, "Tue 00:00")] {
            let u = usage(.claude, MockIO.emptied(.claude).replacingOccurrences(of: "  status", with: line))
            #expect(u?["week_left"] as? Int == percent)
            #expect(u?["week_reset"] as? String == reset)
            #expect(u?["five_left"] == nil)
        }
        let current = usage(.codex, MockIO.emptied(.codex).replacingOccurrences(of: "  status · line", with: codex))
        #expect(current?["week_left"] as? Int == 58)
        #expect(current?["five_left"] == nil)
        // The recorded Codex 0.166.0, Claude Code and agy 1.5.9 screens.
        let old = usage(.codex, ComposerTests.codex("›"))
        #expect(old?["five_left"] as? Int == 99)
        #expect(old?["week_left"] as? Int == 56)
        let claude = usage(.claude, ComposerTests.claude("❯"))
        #expect(claude?["five_left"] == nil)
        #expect(claude?["week_left"] as? Int == 9)
        let agy = usage(.agy, AgyDeliveryTests.idle)
        #expect(agy?["five_left"] as? Int == 90)
        #expect(agy?["five_reset"] as? String == "13:00")
        #expect(agy?["week_left"] as? Int == 90)
    }

    @Test func unknownFormatsAndQuotedHistoryAreNotBudgets() {
        let plain = MockIO.emptied(.codex)
        for text in [plain, codex + "\n" + plain, MockIO.screen(.codex, holding: codex),
                     "■ You've hit your usage limit.\n  Later response\n" + plain,
                     plain + "  Context 0% left", plain + "  weekly 109% left",
                     plain + "  wk 0% left (resets 6d1h)", plain + "  weekly 0% left in my plan"] {
            #expect(usage(.codex, text) == nil)
        }
        #expect(usage(.pi, AgyDeliveryTests.idle) == nil)
        #expect(usage(.claude, plain + codex) == nil)
    }

    func monday(hour: Int, minute: Int, second: Int = 0) -> Date {
        Calendar.current.date(from: DateComponents(year: 2025, month: 9, day: 1, hour: hour, minute: minute, second: second))!
    }

    @Test func exhaustionHoldsUntilRecoveryAndAnswersTheSenderImmediately() {
        let r = Rig(kind: .agy)
        r.clock = monday(hour: 12, minute: 30)
        r.io.screen = AgyDeliveryTests.idle.replacingOccurrences(of: "5h 90%", with: "5h 0%")
        let result = r.send("work")
        #expect(result["delivered"] as? Bool == false)
        #expect(result["queued"] as? Int == 1)
        #expect((result["note"] as? String)?.contains("13:00") == true)
        #expect((result["usage"] as? [String: Any])?["exhausted"] as? Bool == true)
        r.wait(3)
        #expect(r.io.written.isEmpty)
        r.io.screen = AgyDeliveryTests.idle.replacingOccurrences(of: "5h 90%", with: "5h <1%")
        r.wait(1)
        #expect(r.io.typed == "[from: fable] work\r")
        #expect(r.bus.info("worker")?.queued == 0)
    }

    @Test func aLowWindowWarnsOnlyOnceUntilItRecovers() {
        let r = Rig(kind: .claude)
        let coordinator = MockIO(kind: .codex)
        _ = r.bus.add(name: "lead", kind: .codex, io: coordinator)
        r.bus.setState("lead", .idle)
        r.bus.setCoordinator("lead")
        func week(_ percent: String) {
            r.io.screen = ComposerTests.claude("❯").replacingOccurrences(of: "9%", with: percent)
            r.wait(2)
        }
        week("10%")
        #expect(coordinator.typed.isEmpty)
        week("9%")
        #expect(coordinator.typed.contains("weekly 9% left"))
        week("8%")
        #expect(coordinator.written.filter { $0 == Delivery.enter }.count == 1)
        week("80%")
        week("<1%")
        #expect(coordinator.written.filter { $0 == Delivery.enter }.count == 2)
        #expect(r.bus.info("worker")?.usage?.weekBelowOne == true)
        #expect(r.bus.info("worker")?.usage?.exhausted == false)
    }

    @Test func agyWeeklyResetReachesBothTheStripAndTheSender() {
        let r = Rig(kind: .agy)
        r.clock = monday(hour: 23, minute: 59, second: 58)
        func screen(_ amount: Int) -> String {
            AgyDeliveryTests.idle.replacingOccurrences(of: "week 90% left", with: "week \(amount)% left ↻Tue 00:00")
        }
        r.io.screen = screen(10)
        r.bus.tick()
        let low = UsageLine.of(.agy, r.bus.info("worker")?.usage)
        #expect(low?.tone == .low)
        #expect(low?.reset == "Tue 00:00")
        r.io.screen = screen(0)
            .replacingOccurrences(of: "week 0%", with: "week\n0%")
            .replacingOccurrences(of: "Tue 00:00", with: "Tue\n00:00")
        let result = r.send("work")
        #expect(result["delivered"] as? Bool == false)
        #expect((result["note"] as? String)?.contains("weekly until Tue 00:00") == true)
        #expect((result["usage"] as? [String: Any])?["week_reset"] as? String == "Tue 00:00")
        #expect(UsageLine.of(.agy, r.bus.info("worker")?.usage)?.reset == "Tue 00:00")
        r.wait(1)
        #expect(r.io.written.isEmpty)
        r.wait(1)
        #expect(r.enters == 1)
    }

    @Test func aWeeklyLimitNeverBorrowsTheFiveHourReset() {
        let r = Rig(kind: .agy)
        r.io.screen = AgyDeliveryTests.idle.replacingOccurrences(of: "week 90%", with: "week 0%")
        let res = r.send("work")
        #expect(res["delivered"] as? Bool == true)
        #expect(r.enters == 1)
        #expect((res["note"] as? String)?.contains("reset unknown") == true)
        #expect((res["note"] as? String)?.contains("13:00") == false)
        #expect((res["note"] as? String)?.contains("weekly") == true)
        let panes = r.bus.handle(path: "/panes", token: r.sender, body: body([:]))
        let info = (json(panes.body)["panes"] as? [[String: Any]])?.first { $0["name"] as? String == "worker" }
        #expect((info?["usage"] as? [String: Any])?["week_left"] as? Int == 0)
    }

    @Test func exhaustionBetweenPasteAndEnterHoldsEnter() {
        let r = Rig(kind: .agy, submitDelay: 0.15)
        r.clock = monday(hour: 12, minute: 30)
        r.io.screen = MockIO.emptied(.agy)
        r.send("work")
        let echo = MockIO.screen(.agy, holding: "[from: fable] work")
        r.io.screen = echo.replacingOccurrences(of: "5h 90%", with: "5h 0%")
        r.fire()
        #expect(r.enters == 0)
        r.io.screen = echo
        r.wait(1)
        #expect(r.enters == 1)
    }

    @Test func aStaticZeroCannotRenewItsOwnDeadline() {
        let start = monday(hour: 12, minute: 59, second: 58)
        let five = AgyDeliveryTests.idle.replacingOccurrences(of: "5h 90%", with: "5h 0%")
        let midnight = monday(hour: 23, minute: 59, second: 58)
        let week = MockIO.emptied(.claude).replacingOccurrences(of: "  status", with: remote)
            .replacingOccurrences(of: "92%", with: "0%")
        let duration = MockIO.emptied(.claude).replacingOccurrences(of: "  status", with: local)
            .replacingOccurrences(of: "91%", with: "0%")
        for (kind, screen, now, seconds) in [
            (HarnessKind.agy, five, start, 2),
            (.agy, five.replacingOccurrences(of: "13:00", with: "00:00"), midnight, 2),
            (.claude, week, midnight, 2),
            (.claude, duration, start, 6 * 86400 + 3600)
        ] {
            let r = Rig(kind: kind)
            r.clock = now
            r.io.screen = screen
            #expect(r.send("work")["delivered"] as? Bool == false)
            r.clock += TimeInterval(seconds - 1)
            r.bus.tick()
            #expect(r.io.written.isEmpty)
            r.wait(1)
            #expect(r.enters == 1)
            #expect(r.send("follow up")["delivered"] as? Bool == true)
        }
    }

    @Test func anUndatedRefusalIsReportedWithoutHolding() {
        let r = Rig(kind: .codex)
        r.io.screen = "■ You've hit your usage limit.\n" + MockIO.emptied(.codex)
        let res = r.send("work")
        #expect(res["delivered"] as? Bool == true)
        #expect((res["note"] as? String)?.contains("reset unknown") == true)
        #expect(r.enters == 1)
    }
}
