import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct PaneLauncherTests {
    private func launcher(_ bus: Bus) -> PaneLauncher {
        PaneLauncher(roster: PaneRoster(bus: bus), roles: nil, port: 7788, loginShell: "/bin/sh")
    }

    private func pane(_ kind: HarnessKind, host: String = "", session: String? = nil) -> SavedPane {
        SavedPane(kind: kind, host: host, directory: "", name: "worker", unrestricted: false, session: session)
    }

    @Test func aReplacedPaneIsUnaffectedByTheOldHostProbe() async {
        let bus = Bus(), launch = launcher(bus), old = MockIO(), new = MockIO()
        let token = bus.add(name: "worker", kind: .claude, host: "box", io: old)
        launch.probe = { _ in
            bus.remove("worker")
            _ = bus.add(name: "worker", kind: .claude, host: "box", io: new)
            return (.windows, nil, "old warning")
        }
        let plan = await launch.prepare(old, pane: pane(.claude, host: "box"), token: token, reopened: false) { _ in
            Issue.record("late host result reached the replacement")
        }
        #expect(plan == nil)
        #expect(launch.remotePorts.isEmpty)
    }

    @Test func savedRunnerDoesNotEvenProbeTheHost() async {
        let bus = Bus(), launch = launcher(bus), io = MockIO()
        let token = bus.add(name: "worker", kind: .runner, host: "box", io: io)
        launch.probe = { _ in
            Issue.record("Unexpected SSH probe")
            return (.posix, nil, nil)
        }
        let plan = await launch.prepare(io, pane: pane(.runner, host: "box"), token: token, reopened: true) { _ in }
        #expect(plan == nil && launch.remotePorts.isEmpty)
    }

    @Test func aHostProbeFollowsARenameAndReleasesItsForwardOnClose() async throws {
        let bus = Bus(), launch = launcher(bus), io = MockIO()
        let token = bus.add(name: "worker", kind: .claude, host: "box", io: io)
        launch.probe = { _ in
            #expect(bus.rename("worker", to: "other") == nil)
            return (.posix, nil, nil)
        }
        let result = await launch.prepare(io, pane: pane(.claude, host: "box"), token: token, reopened: false) { _ in }
        let plan = try #require(result)
        #expect(plan.environment["DOJO_PANE"] == "other")
        #expect(launch.remotePorts.count == 1)
        launch.closed(io)
        #expect(launch.remotePorts.isEmpty)
    }

    @Test func aPreviewRestoresTheSessionWithoutStartingAnAgent() async {
        let bus = Bus(), launch = launcher(bus), io = MockIO()
        let token = bus.add(name: "worker", kind: .deshi, io: io)
        for previous in [nil, "session1"] as [String?] {
            var fresh = false, saved = false
            let plan = await launch.prepare(io, pane: pane(.deshi, session: previous), token: token,
                                            reopened: true, previewOnly: true) { update in
                switch update {
                case .startedFresh: fresh = true
                case .session: saved = true
                default: Issue.record("a preview must not look for a server")
                }
            }
            #expect(plan == nil && saved)
            #expect(fresh == (previous == nil))
            if let previous { #expect(bus.sessionId("worker") == previous) }
            else { #expect(bus.sessionId("worker") != nil) }
        }
    }
}

extension PaneLauncherTests {
    @Test func aReplacedTerminalCannotExitOrHoldTheNewPane() throws {
        let bus = Bus(), old = MockIO()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let desktop = DesktopSession<MockIO>(bus: bus, roles: RunnerRoles(program: nil, home: nil),
                                            useRoles: false, state: StatePaths(root: root), port: 7788,
                                            loginShell: "/bin/sh", items: { [] })
        let opening = try desktop.roster.opening(.codex, host: "", name: "worker", directory: "")
        let (pane, _) = desktop.register(old, opening: opening, kind: .codex, unrestricted: false, unattended: false)
        let finish = try #require(old.onExit), input = try #require(old.onOwnerInput)
        desktop.remove(pane, preservingPendingReads: false)
        let current = MockIO()
        _ = bus.add(name: "worker", kind: .codex, io: current)
        var changes = 0
        bus.onChange = { changes += 1 }
        input(.text)
        finish(0)
        #expect(changes == 0)
        #expect(bus.info("worker")?.state == .starting)
    }
}
