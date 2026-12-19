import Foundation
import Testing
@testable import XHSCore

/// Runner on this computer starts from the Runner tab, through the controller. The (+) sheet opens terminals only,
/// a Runner pane is for an SSH host, and a pane with no role set up is told how to set one up.
@Suite struct LocalRunnerTests {
    @MainActor @Test func withTheControllerAndNoRoleAPaneIsToldToSetUpPrimary() async throws {
        let home = try RunnerControlTests.folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let program = home.appendingPathComponent("dojo")
        let roles = RunnerRoles(program: program, home: home.path)
        func resolve(_ kind: HarnessKind) async -> RunnerRoles.Choice {
            await roles.resolve(kind, stillOpen: { true }, loading: { _ in })
        }
        // No controller beside the app: the pane looks for a Runner as before.
        #expect(await resolve(.pi) == .legacy)
        // The controller beside it, never run here: no role and no override is no Runner of this computer's.
        let helper = home.appendingPathComponent("dojo-runner")
        try Data("#!/bin/sh\nexit 9\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        #expect(await resolve(.pi) == .unset)
        #expect(await resolve(.deshi) == .unset)
        #expect(await resolve(.codex) == .legacy)
    }

    @Test func theSetupStepsNameTheRunnerTabAndAPaneIsToldToOpenAgain() {
        #expect(RunnerRoles.setupSteps.contains("Runner tab") && RunnerRoles.setupSteps.contains("Start Primary"))
        #expect(RunnerRoles.setupSteps.contains("Manage"))
        #expect(RunnerRoles.paneSetupSteps.hasPrefix(RunnerRoles.setupSteps))
        #expect(RunnerRoles.paneSetupSteps.hasSuffix("Then open this pane again."))
        #expect(!RunnerRoles.setupSteps.contains("\u{2014}"))
    }

    @Test func thePickerSaysWhichRunnerPiAndDeshiUseAndNothingForOthers() {
        func line(_ kind: HarnessKind, _ host: String = "", pane: String? = nil, controller: Bool = true) -> String {
            LocalRunner.pickerLine(kind: kind, host: host, hostPane: pane, controller: controller)
        }
        // Either agent may be given Helper, or fall back to a host's Runner pane: the line promises no role.
        #expect(line(.pi) == "Uses the Runner role assigned to it, or a Runner pane on an SSH host when no role is set up. "
                + "Check the assigned role and available servers in the Runner tab.")
        #expect(!line(.pi).contains("Primary") && line(.deshi) == line(.pi))
        #expect(line(.claude).isEmpty && line(.codex).isEmpty && line(.agy).isEmpty)
        #expect(line(.pi, "box", pane: "runner-1") == "Uses the Runner pane runner-1 on box.")
        #expect(line(.deshi, "box").hasPrefix("Uses what answers on port 8080 of box."))
        #expect(line(.pi, controller: false) == "Uses what answers on 127.0.0.1:8080.")
    }

    @Test func aSavedRunnerPaneOfThisComputerIsNotReopenedAndAHostsIs() {
        let local = SavedPane(kind: .runner, host: "", directory: "", name: "runner-1", unrestricted: false, session: nil)
        let remote = SavedPane(kind: .runner, host: "box", directory: "", name: "runner-2", unrestricted: false, session: nil)
        let agent = SavedPane(kind: .pi, host: "", directory: "", name: "pi-1", unrestricted: false, session: nil)
        #expect(local.isLocalRunner && !remote.isLocalRunner && !agent.isLocalRunner)
        #expect(LocalRunner.notReopened("runner-1").hasPrefix("runner-1 was not reopened"))
        #expect(LocalRunner.refusal.contains("Runner tab"))
    }

    @Test func thePaneTextsPointAtTheRunnerTab() {
        #expect(Launcher.hostModelLookup.contains("Runner tab"))
        #expect(!Launcher.hostModelLookup.contains("Add a Runner pane"))
        let offline = Launcher.runnerOfflinePlan(kind: .pi).args.last ?? ""
        #expect(offline.contains("no Runner controller") && offline.contains("add pi again"))
        #expect(!offline.contains("the + button"))
    }
}
