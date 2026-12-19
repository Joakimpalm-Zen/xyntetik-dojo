import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct PaneRosterTests {
    private func saved(_ name: String, kind: HarnessKind = .codex, reads: [String] = [], coordinator: Bool = false) -> SavedPane {
        SavedPane(kind: kind, host: "", directory: "", name: name, unrestricted: false, session: nil,
                  coordinator: coordinator, mayRead: reads)
    }

    @Test func aSavedNameCanOnlyBeTakenByItsOwnRetry() throws {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        _ = bus.add(name: "codex-1", kind: .codex)
        roster.waiting = [saved("codex-2")]
        #expect(try roster.opening(.codex, host: "", name: "", directory: "").name == "codex-3")
        #expect(roster.nameProblem("codex-2", excluding: "codex-1") != nil)
        #expect(throws: PaneRoster.Refusal.self) {
            try roster.opening(.codex, host: "", name: " CODEX-2 ", directory: "")
        }
        let retry = try roster.opening(.codex, host: "", name: " CODEX-2 ", directory: "", claiming: "codex-2")
        #expect(retry.name == "codex-2")
        roster.waiting.append(saved("codex-2"))
        #expect(throws: PaneRoster.Refusal.self) {
            try roster.opening(.codex, host: "", name: "codex-2", directory: "", claiming: "codex-2")
        }
    }

    @Test func validateBeforeReplacingAnExitedHostRunner() throws {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        _ = bus.add(name: "runner-1", kind: .runner, host: "box")
        for host in ["", " box "] {
            #expect(throws: PaneRoster.Refusal.self) { try roster.opening(.runner, host: host, name: "", directory: "") }
        }
        bus.setState("runner-1", .exited)
        #expect(throws: PaneRoster.Refusal.self) { try roster.opening(.runner, host: "box", name: "bad name", directory: "") }
        let plan = try roster.opening(.runner, host: " box ", name: "", directory: " ~/on-host ")
        #expect(plan.name == "runner-1" && plan.replacing == ["runner-1"])
        #expect(plan.host == "box" && plan.directory == "~/on-host")
        #expect(bus.names == ["runner-1"])
    }

    @Test func onlyLocalDeshiCanTakeAnAssignment() throws {
        let roster = PaneRoster(bus: Bus())
        let issue = IssueLink(id: "M2", store: "/plan").assigned()
        let plan = try roster.opening(.deshi, host: "", name: " Worker ", directory: "~", issue: issue)
        #expect(plan.name == "worker" && plan.directory == NSHomeDirectory())
        #expect(plan.issue == issue)
        for (kind, host) in [(HarnessKind.pi, ""), (.deshi, "box")] {
            #expect(throws: PaneRoster.Refusal.self) {
                try roster.opening(kind, host: host, name: "", directory: "", issue: issue)
            }
        }
        #expect(throws: PaneRoster.Refusal.self) {
            try roster.opening(.deshi, host: "", name: "", directory: "/missing-\(UUID())")
        }
    }
}

extension PaneRosterTests {
    private func register(_ pane: SavedPane, on bus: Bus) -> String? {
        _ = bus.add(name: pane.name, kind: pane.kind, host: pane.host)
        bus.setSession(pane.name, pane.session)
        return nil
    }

    @Test func aPartialRestoreKeepsBothDirectionsOfAGrantAcrossARenameAndQuit() throws {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        let first = saved("ready", reads: ["waiting"])
        roster.waiting = [first, saved("waiting", reads: ["ready"], coordinator: true)]
        let message = roster.reopen { pane in
            #expect(roster.keepingList)
            return pane.name == "waiting" ? "missing folder" : register(pane, on: bus)
        }
        #expect(message == "waiting: missing folder")
        #expect(!roster.keepingList && bus.info("ready")?.reads == [])
        #expect(bus.rename("ready", to: "other") == nil)
        roster.renamed("ready", to: "other")
        let next = Bus(), relaunched = PaneRoster(bus: next)
        relaunched.waiting = roster.snapshot([saved("other")])
        #expect(relaunched.waiting.map(\.mayRead) == [["waiting"], ["other"]])
        #expect(relaunched.reopen { register($0, on: next) } == "")
        #expect(next.info("other")?.reads == ["waiting"])
        #expect(next.info("waiting")?.reads == ["other"])
        #expect(next.coordinatorName == "waiting")
        #expect(relaunched.waiting.isEmpty)
    }

    @Test func aReusedNameNeverReceivesOldPermissions() {
        for dismiss in [true, false] {
            let bus = Bus(), roster = PaneRoster(bus: bus)
            roster.waiting = [saved("a", reads: ["b"]), saved("b", reads: ["a"])]
            _ = roster.reopen { $0.name == "b" ? "unavailable" : register($0, on: bus) }
            if dismiss {
                roster.dismiss()
                _ = register(saved("b"), on: bus)
            } else {
                roster.closed("a")
                bus.remove("a")
                _ = register(saved("a"), on: bus)
                _ = roster.reopen { register($0, on: bus) }
            }
            #expect(bus.info("a")?.reads == [])
            #expect(bus.info("b")?.reads == [])
        }
    }

    @Test func replacingAnExitedRunnerUpdatesReadersOnBothSidesOfItInTheSavedList() {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        _ = bus.add(name: "old", kind: .runner, host: "box")
        bus.setState("old", .exited)
        let runner = SavedPane(kind: .runner, host: "box", directory: "", name: "new", unrestricted: false, session: nil)
        let before = saved("before", reads: ["old"])
        let after = saved("after", reads: ["old", "before"])
        roster.waiting = [before, runner, after]
        let message = roster.reopen { pane in
            if pane.kind == .runner {
                roster.closed("old")
                bus.remove("old")
            }
            return register(pane, on: bus)
        }
        #expect(message.isEmpty)
        #expect(roster.waiting.isEmpty)
        #expect(bus.info("before")?.reads == [])
        #expect(bus.info("after")?.reads == ["before"])
        #expect(roster.snapshot([before, runner, after]).map(\.name) == ["before", "new", "after"])
    }

    @Test func aReconnectRestoresTheSessionAndBothGrants() {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        let pane = SavedPane(kind: .codex, host: "box", directory: "/work", name: "remote",
                             unrestricted: false, session: "test123", coordinator: true, mayRead: ["local"])
        roster.waiting = [saved("local", reads: ["remote"]), pane, saved("waiting")]
        _ = roster.reopen { $0.name == "waiting" ? "missing folder" : register($0, on: bus) }
        #expect(roster.setRead("remote", of: "waiting", allowed: true) == nil)
        #expect(!roster.canReconnect("remote"))
        bus.setState("remote", .exited)
        #expect(roster.canReconnect("remote"))
        let problem = roster.reconnect(pane) { previous in
            #expect(previous == pane)
            bus.remove(previous.name)
            return register(previous, on: bus)
        }
        #expect(problem == nil)
        #expect(bus.info("remote")?.reads == ["local"] && bus.info("local")?.reads == ["remote"])
        #expect(roster.reopen { register($0, on: bus) }.isEmpty)
        #expect(bus.info("remote")?.reads == ["local", "waiting"])
        #expect(bus.coordinatorName == "remote")
    }
}
