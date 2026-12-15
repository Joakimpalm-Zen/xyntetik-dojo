import Foundation
import Testing
@testable import XHSCore

@MainActor @Suite struct RemoteComposerTests {
    // The visible rows of a 100-column SSH pane, read on December 15.
    // The two ctx values are from the captured status change in D84.
    func screen(_ text: String = "", context: String = "0% 0/1M", extra: String = "") -> String {
        let rule = String(repeating: "─", count: 100)
        return [
            "                                                            ✔ Update installed · /restart to apply",
            rule, "❯\u{a0}" + text, rule,
            "   ctx " + context + "  Opus 5.5  effort high · think  7d 94% left ↻Tue 00:00  base  ~ " + extra,
            "  ⏵⏵ bypass permissions on · 1 shell · esc to interrupt · ↓ to manage"
        ].joined(separator: "\n")
    }

    @Test func aStatusCounterChangingUnitsIsStillTheSameFooter() {
        let rig = PromptHookLostTests.Rig(submitDelay: 0.15)
        rig.io.screen = screen()
        rig.send("report")
        #expect(!rig.io.typed.isEmpty)
        rig.io.screen = screen(rig.io.typed, context: "25% 99k/1M")
        rig.fire()
        #expect(rig.enters == 1)
    }

    @Test func aDelayedEchoAndAChangedFooterGiveDifferentReasons() {
        let rig = PromptHookLostTests.Rig(submitDelay: 0.15)
        rig.io.screen = screen()
        rig.send("report")
        rig.fire()
        #expect(rig.enters == 0)
        #expect(rig.recorded("enter").last?["why"] as? String == "waiting for the paste to appear")
        #expect((rig.send("next")["note"] as? String)?.contains("paste to appear") == true)
        rig.io.screen = screen(rig.io.typed, extra: " new words")
        rig.wait(1)
        #expect(rig.enters == 0)
        #expect(rig.recorded("enter").last?["why"] as? String == "composer footer changed")
        #expect(!String(describing: rig.recorded("enter")).contains("new words"))
        rig.io.screen = screen(rig.io.typed)
        rig.wait(1)
        #expect(rig.enters == 1)
    }
}
