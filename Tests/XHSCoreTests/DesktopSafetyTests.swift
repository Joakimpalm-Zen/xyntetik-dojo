import Foundation
import Testing
@testable import XHSCore

@Suite struct DesktopSafetyTests {
    @Test func typedFieldsAreSingleLinesAndNeverBooleans() {
        for field in [true, "one\u{85}two", "one\u{2028}two", "one\u{2029}two"] as [Any] {
            if case .success = Typed.render(type: "assign", fields: ["item": "A", "what": field]) {
                Issue.record("invalid card accepted")
            }
        }
    }

    @Test func wrappedToken() {
        let result = Redact.apply("abcdefgh\n    ijklmnop", tokens: ["abcdefghijklmnop"])
        #expect(result.count == 1)
        #expect(!result.text.contains("ijklmnop"))
    }

    @Test func remoteTokenIsNeverAnArgument() throws {
        for shell in [RemoteShell.posix, .windows] {
            let plan = Launcher.plan(kind: .codex, paneName: "worker", host: "box", port: 7788,
                                     token: "private-value", runnerModel: nil, loginShell: "/usr/bin/fish", remoteShell: shell)
            #expect(!plan.args.joined().contains("private-value"))
            let remote = try #require(shellArgs(plan.args[3]).last)
            #expect(!(Launcher.windowsInnerCommand(remote) ?? remote).contains("private-value"))
        }
    }

    @Test func loginEnvironmentIsFresh() {
        let env = Launcher.paneEnvironment(from: ["DOJO_STUDIO":"x", "DOJO_TOKEN":"old", "HOME":"test"], adding: ["DOJO_TOKEN":"new"])
        #expect(env["DOJO_STUDIO"] == nil && env["DOJO_TOKEN"] == "new")
        #expect(Launcher.reportsHooks.contains(.deshi))
        #expect(!Launcher.probeNote(error: "bad\u{1b}[0m").contains("\u{1b}"))
    }

    @Test func piRequiresTwoRulesAroundOneBlankLine() {
        let start = "────────────\n"
        let end = "\n────────────\nstatus"
        #expect(Composer.shownEmpty(kind: .pi, screen: start + end))
        #expect(!Composer.shownEmpty(kind: .pi, screen: start + "unfinished" + end))
    }

    @Test func dialogueAfterPath() {
        for row in ["Allow /bin/date? Press enter to confirm", "/permissions - enter to select", "Continue (y/n)", "Continue [y/n]"] {
            #expect(Composer.hasKeyHint(row))
        }
        #expect(!Composer.shownEmpty(kind: .codex, screen: "› Waiting for startup"))
        #expect(!Composer.arrived("short", rows: ["[Pasted Content 2011 chars]"], standIn: "[Pasted Content ", before: nil))
    }
}

@MainActor @Suite struct TerminalLifetimeTests {
    @Test func aSplitTagFinishesBeforeTheNextSession() {
        let filter = OutputStreamFilter()
        var received = [UInt8]()
        filter.receive(Array("[fro".utf8)) { received += $0 }
        #expect(received.isEmpty)
        filter.finish { received += $0 }
        #expect(String(decoding: received, as: UTF8.self) == "[fro")
        filter.finish { received += $0 }
        #expect(received.count == 4)
    }

    @Test func onlyWebAndMailLinksOpenDirectly() {
        for target in ["https://example.org", "HTTP://example.org", "mailto:a@example.org"] {
            #expect(TerminalLink.opensDirectly(URL(string: target)!))
        }
        for target in ["file:///etc", "ssh://example.org", "custom:action", "smb://example.org", "relative"] {
            #expect(!TerminalLink.opensDirectly(URL(string: target)!))
        }
    }
}
