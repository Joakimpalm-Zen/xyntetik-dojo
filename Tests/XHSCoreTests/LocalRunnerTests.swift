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

extension LocalRunnerTests {
    private func host(_ name: String, _ state: PaneState = .running) -> Bus.Info {
        Bus.Info(name: name, kind: .runner, host: name, state: state, queued: 0, model: "", draft: false,
                 noComposer: false, needsOwnerEnter: false, role: "", reads: [], label: "", since: Date(), idleFlag: nil)
    }

    @MainActor @Test func aRoleOrRefusalNeverProbesAnotherServer() async {
        let target = RunnerRoles.Target(url: "http://example.test/v1", model: "small", role: "helper", instance: nil,
                                        endpoint: "remote")
        for kind in [HarnessKind.pi, .deshi] {
            func route(_ choice: RunnerRoles.Choice) async -> LocalRunner.Route? {
                await LocalRunner.route(kind, choice: choice, stillOpen: { true }, panes: { [host("box")] },
                                        forward: { $0.host }, fetch: { _ in Issue.record("Unexpected probe"); return nil })
            }
            let selected = await route(.selected(target))
            #expect(selected == .ready(model: "small", url: target.url, target: target))
            #expect(selected?.header == "Helper · small")
            #expect(await route(.blocked("busy")) == .refused("Runner unavailable", Launcher.runnerRoleError("busy")))
        }
    }

    @MainActor @Test func onlyLegacyLaunchMayTryTheDefaultLocalPort() async {
        var probes = [String]()
        let panes = [host("first"), host("second"), host(""), host("closed", .exited)]
        func route(_ choice: RunnerRoles.Choice, serving: String?) async -> LocalRunner.Route? {
            await LocalRunner.route(.deshi, choice: choice, stillOpen: { true }, panes: { panes }, forward: { $0.host }) {
                probes.append($0)
                return $0 == serving ? "small" : nil
            }
        }
        #expect(await route(.unset, serving: "first") == .ready(model: "small", url: "first", target: nil))
        #expect(probes == ["second", "first"])
        probes.removeAll()
        #expect(await route(.unset, serving: Launcher.runnerURL) ==
                .refused("Runner not set up", Launcher.runnerRoleError(RunnerRoles.paneSetupSteps)))
        #expect(probes == ["second", "first"])
        probes.removeAll()
        #expect(await route(.legacy, serving: Launcher.runnerURL) == .ready(model: "small", url: nil, target: nil))
        #expect(probes == [Launcher.runnerURL])
        probes.removeAll()
        #expect(await route(.legacy, serving: nil) == .refused("Runner offline", Launcher.runnerOfflinePlan(kind: .deshi)))
        #expect(probes == [Launcher.runnerURL, "second", "first"])
    }

    @MainActor @Test func closingThePaneDuringAProbeEndsTheSearch() async {
        var open = true
        var probes = [String]()
        let route = await LocalRunner.route(.pi, choice: .unset, stillOpen: { open },
                                             panes: { [host("first"), host("second")] }, forward: { $0.host }) {
            probes.append($0)
            open = false
            return nil
        }
        #expect(route == nil)
        #expect(probes == ["second"])
    }
}
