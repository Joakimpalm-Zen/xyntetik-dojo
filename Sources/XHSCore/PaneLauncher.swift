import Foundation

/// Prepares a pane's process after the desktop has created its terminal.
/// A window owns its SSH forwards and asks the local pi about session support once.
@MainActor public final class PaneLauncher {
    public enum Update {
        case session, startedFresh
        case target(RunnerRoles.Target)
        case remoteShell(RemoteShell)
        case note(String)
    }

    private let roster: PaneRoster
    private var bus: Bus { roster.bus }
    private let roles: RunnerRoles?
    private let port: Int
    private let loginShell: String
    private var piFlagCheck: Task<Bool, Never>?
    private(set) var remotePorts: [ObjectIdentifier: Int] = [:]
    private var runnerForwards: [ObjectIdentifier: Int] = [:]
    var portIsFree: (Int) -> Bool = Launcher.portIsFree
    var probe: (String) async -> (RemoteShell, String?, String?) = { await Launcher.probeRemoteShell(host: $0) }

    public init(roster: PaneRoster, roles: RunnerRoles?, port: Int, loginShell: String) {
        self.roster = roster
        self.roles = roles
        self.port = port
        self.loginShell = loginShell
    }

    public func closed(_ terminal: PaneIO) {
        remotePorts[ObjectIdentifier(terminal)] = nil
        runnerForwards[ObjectIdentifier(terminal)] = nil
    }

    func runnerURL(for name: String) -> String? {
        guard let terminal = bus.terminal(name), let port = runnerForwards[ObjectIdentifier(terminal)] else { return nil }
        return Launcher.runnerURL(forward: port)
    }

    public func fillRunnerHeaders() {
        for pane in bus.all where pane.kind == .runner && pane.state == .running &&
            (pane.model.isEmpty || pane.model.hasPrefix("fetching ")) {
            guard let terminal = bus.terminal(pane.name), let url = runnerURL(for: pane.name) else { continue }
            Task {
                guard let served = await Launcher.fetchServed(at: url), let name = bus.name(of: terminal),
                      runnerURL(for: name) == url else { return }
                bus.setModel(name, served.model)
            }
        }
    }

    private func piListsSession() async -> Bool {
        let shell = loginShell
        let check = piFlagCheck ?? Task { await Launcher.helpLists("--session-id", command: "pi --help", loginShell: shell) }
        piFlagCheck = check
        return await check.value
    }

    /// Keep a new session before waiting for a model. A smoke check can stop
    /// here and inspect the pane header without starting a program.
    public func prepare(_ terminal: PaneIO, pane: SavedPane, token: String, reopened: Bool,
                        previewOnly: Bool = false, update: (Update) -> Void) async -> LaunchPlan? {
        let kind = pane.kind, host = pane.host
        guard bus.name(of: terminal) != nil else { return nil }
        var session = pane.session
        if kind == .pi {
            let listed = host.isEmpty ? await piListsSession() : false
            session = Launcher.piSession(saved: session, host: host, listed: listed, newId: UUID().uuidString.lowercased())
        } else if kind == .deshi {
            session = session ?? UUID().uuidString.lowercased()
        }
        if kind.usesRunner {
            guard let name = bus.name(of: terminal) else { return nil }
            bus.setSession(name, session)
            update(.session)
        }
        if Launcher.startsFresh(kind: kind, reopened: reopened, saved: pane.session, session: session) {
            update(.startedFresh)
        }
        guard !previewOnly else { return nil }
        if !host.isEmpty {
            return await remote(terminal, pane: pane, token: token, session: session, update: update)
        }

        var model: String?, url: String?, role: String?
        if kind.usesRunner {
            let open = { self.bus.name(of: terminal) != nil }
            let choice = await roles?.resolve(kind, stillOpen: open) { message in
                if let name = self.bus.name(of: terminal) { self.bus.setModel(name, message) }
            } ?? .legacy
            guard let route = await LocalRunner.route(kind, choice: choice, stillOpen: open, panes: { self.bus.all },
                                                      forward: { self.runnerURL(for: $0.name) }),
                  let name = bus.name(of: terminal) else { return nil }
            bus.setModel(name, route.header)
            switch route {
            case .refused(_, let plan): return plan
            case .ready(let served, let address, let target):
                if let target { update(.target(target)) }
                model = served
                url = address
                role = target?.role
            }
        }
        guard let name = bus.name(of: terminal) else { return nil }
        return Launcher.plan(kind: kind, paneName: name, host: nil, port: port, token: token,
                             runnerModel: model, loginShell: loginShell, directory: pane.directory,
                             unrestricted: pane.unrestricted, unattended: pane.unattended, session: session,
                             runnerURL: url, runnerRole: role, issue: pane.issue)
    }

    private func remote(_ terminal: PaneIO, pane: SavedPane, token: String, session: String?,
                        update: (Update) -> Void) async -> LaunchPlan? {
        let (shell, bash, note) = await probe(pane.host)
        guard let name = bus.name(of: terminal) else { return nil }
        let id = ObjectIdentifier(terminal)
        var forward: Int?
        if pane.kind == .runner {
            guard let free = Launcher.runnerForwardPort(taken: Set(runnerForwards.values), isFree: portIsFree) else {
                update(.note("No port in \(Launcher.runnerForwardPorts) is free here for this host's Runner.\r\n"))
                return nil
            }
            forward = free
            runnerForwards[id] = free
        }
        let remotePort = Launcher.remotePort(taken: Set(remotePorts.values))
        remotePorts[id] = remotePort
        let useHostRunner = pane.kind.usesRunner && roster.runnerPane(host: pane.host) != nil
        update(.remoteShell(shell))
        if let note { update(.note(note + "\r\n\r\n")) }
        return Launcher.plan(kind: pane.kind, paneName: name, host: pane.host, port: port, token: token,
                             runnerModel: nil, loginShell: loginShell, remoteShell: shell, directory: pane.directory,
                             unrestricted: pane.unrestricted, unattended: pane.unattended, remotePort: remotePort,
                             session: session, runnerForward: forward, runnerURL: useHostRunner ? Launcher.hostRunnerURL : nil,
                             msysBash: bash)
    }
}
