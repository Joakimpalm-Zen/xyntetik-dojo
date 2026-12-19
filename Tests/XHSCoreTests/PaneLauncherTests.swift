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
        let token = bus.add(name: "worker", kind: .runner, host: "box", io: old)
        launch.probe = { _ in
            bus.remove("worker")
            _ = bus.add(name: "worker", kind: .runner, host: "box", io: new)
            return (.windows, nil, "old warning")
        }
        let plan = await launch.prepare(old, pane: pane(.runner, host: "box"), token: token, reopened: false) { _ in
            Issue.record("late host result reached the replacement")
        }
        #expect(plan == nil)
        #expect(launch.runnerURL(for: "worker") == nil)
    }

    @Test func noFreeForwardLeavesBothPortsUnreserved() async {
        let bus = Bus(), launch = launcher(bus), io = MockIO()
        let token = bus.add(name: "worker", kind: .runner, host: "box", io: io)
        launch.probe = { _ in (.posix, nil, nil) }
        launch.portIsFree = { _ in false }
        var note = ""
        let plan = await launch.prepare(io, pane: pane(.runner, host: "box"), token: token, reopened: false) {
            if case .note(let text) = $0 { note = text }
        }
        #expect(plan == nil && note.contains("No port"))
        #expect(launch.runnerURL(for: "worker") == nil)
        #expect(launch.remotePorts.isEmpty)
    }

    @Test func aHostProbeFollowsARenameAndReleasesItsForwardOnClose() async throws {
        let bus = Bus(), launch = launcher(bus), io = MockIO()
        let token = bus.add(name: "worker", kind: .runner, host: "box", io: io)
        launch.probe = { _ in
            #expect(bus.rename("worker", to: "other") == nil)
            return (.posix, nil, nil)
        }
        let result = await launch.prepare(io, pane: pane(.runner, host: "box"), token: token, reopened: false) { _ in }
        let plan = try #require(result)
        #expect(plan.environment["DOJO_PANE"] == "other")
        #expect(launch.runnerURL(for: "other") != nil)
        launch.closed(io)
        #expect(launch.runnerURL(for: "other") == nil)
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
