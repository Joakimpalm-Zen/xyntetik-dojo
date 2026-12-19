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
