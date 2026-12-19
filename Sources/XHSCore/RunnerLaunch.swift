extension LocalRunner {
    /// A managed target stays attached to the pane for registration and reconnect.
    /// A nil URL leaves the legacy client's default address alone.
    public enum Route: Equatable, Sendable {
        case ready(model: String, url: String?, target: RunnerRoles.Target?)
        case refused(String, LaunchPlan)

        public var header: String {
            switch self {
            case .ready(let model, _, let target):
                return (target.map { $0.role.capitalized + " · " } ?? "") + model
            case .refused(let message, _):
                return message
            }
        }
    }

    /// Resolve a local Pi or Deshi pane once. Only a build without the controller can
    /// ask the default local address. A closed pane needs no launch or error program.
    @MainActor public static func route(
        _ kind: HarnessKind, choice: RunnerRoles.Choice, stillOpen: () -> Bool,
        panes: () -> [Bus.Info], forward: (Bus.Info) -> String?,
        fetch: (String) async -> String? = { await Launcher.fetchRunnerModel(at: $0) }
    ) async -> Route? {
        guard stillOpen() else { return nil }
        switch choice {
        case .selected(let target):
            return .ready(model: target.model, url: target.url, target: target)
        case .blocked(let why):
            return .refused("Runner unavailable", Launcher.runnerRoleError(why))
        case .legacy:
            let model = await fetch(Launcher.runnerURL)
            guard stillOpen() else { return nil }
            if let model { return .ready(model: model, url: nil, target: nil) }
        case .unset:
            break
        }

        // Try serving SSH panes newest first. Stop looking if the requesting pane closed.
        for pane in panes().reversed() where pane.kind == .runner && !pane.host.isEmpty && pane.state == .running {
            guard let url = forward(pane) else { continue }
            let model = await fetch(url)
            guard stillOpen() else { return nil }
            if let model { return .ready(model: model, url: url, target: nil) }
        }
        if choice == .legacy { return .refused("Runner offline", Launcher.runnerOfflinePlan(kind: kind)) }
        return .refused("Runner not set up", Launcher.runnerRoleError(RunnerRoles.paneSetupSteps))
    }
}
