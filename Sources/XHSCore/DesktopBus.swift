import Foundation

/// Files under the state folder chosen for this window.
public struct StatePaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public var hostsFile: URL { root.appendingPathComponent("hosts") }
    public var foldersFile: URL { root.appendingPathComponent("folders") }
    public var panesFile: URL { root.appendingPathComponent("panes.json") }
    public var unrestrictedFile: URL { root.appendingPathComponent("unrestricted") }
    public var notificationsFile: URL { root.appendingPathComponent("notifications") }
    public var relayFile: URL { root.appendingPathComponent("relay") }
    public var auditFolder: URL { root.appendingPathComponent("audit") }
    public var liveFile: URL { root.appendingPathComponent("live.json") }
    public var outsideSwitch: URL { root.appendingPathComponent("outside") }
    public var outsideTokenFile: URL { root.appendingPathComponent("outside-token") }
    public var windowFile: URL { root.appendingPathComponent("window") }
}

/// Start the loopback server and connect it to the window's bus on either desktop.
@MainActor
public final class DesktopBus {
    private(set) var listener: BusServer?
    private var retry: DispatchWorkItem?
    public var active: Bool { listener != nil }

    public init() {}

    public func start(bus: Bus, port: Int, paths: StatePaths, ready: @escaping @MainActor (String?) -> Void) {
        stop()
        bus.relayConfig = paths.relayFile
        listen(bus: bus, port: port, retries: 10, ready: ready)
    }

    public func stop() {
        retry?.cancel()
        retry = nil
        listener?.stop()
        listener = nil
    }

    /// The previous app may still hold the port for a moment. Give it up to five seconds.
    private func listen(bus: Bus, port: Int, retries: Int, ready: @escaping @MainActor (String?) -> Void) {
        do {
            let server = try BusServer(port: UInt16(port)) { path, token, body in
                bus.handle(path: path, token: token, body: body)
            }
            server.deferred = { path, token, body, reply in bus.relay(path: path, token: token, body: body, reply: reply) }
            listener = server
            server.start { [weak self, weak server] error in
                guard let self, let server, listener === server else { return }
                guard let error else { ready(nil); return }
                stop()
                guard retries > 0 else {
                    ready("The bus could not listen on 127.0.0.1:\(port) (\(error)). Is another copy running?")
                    return
                }
                let work = DispatchWorkItem { [weak self] in
                    self?.listen(bus: bus, port: port, retries: retries - 1, ready: ready)
                }
                retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
        } catch {
            ready("The bus could not start on 127.0.0.1:\(port): \(error)")
        }
    }
}

@MainActor public protocol DesktopTerminal: PaneIO {
    var onExit: ((Int32?) -> Void)? { get set }
    var onOwnerInput: ((Bus.OwnerKey) -> Void)? { get set }
    var processID: Int32 { get }
    func stopForMove()
}

/// The identity of a pane is its terminal, independent of its name and position.
public struct DesktopPane<View: DesktopTerminal>: Identifiable, RestorablePane {
    public var id: ObjectIdentifier { ObjectIdentifier(view) }
    public var name: String
    public let kind: HarnessKind
    public let unrestricted, unattended: Bool
    public let view: View
    public let runnerPaneID = UUID().uuidString.lowercased()
    public var runnerTarget: RunnerRoles.Target?
    public var issue: IssueLink?
    public let directory: String
    public var startedFresh = false

    public init(name: String, kind: HarnessKind, unrestricted: Bool, unattended: Bool,
                view: View, issue: IssueLink?, directory: String) {
        self.name = name
        self.kind = kind
        self.unrestricted = unrestricted
        self.unattended = unattended
        self.view = view
        self.issue = issue
        self.directory = directory
    }
}

/// One controller per window. Frontends own the visible list and native focus.
@MainActor public final class DesktopSession<View: DesktopTerminal> {
    public typealias Item = DesktopPane<View>
    public let roster: PaneRoster
    private let launcher: PaneLauncher
    public let outside: OutsideRoute
    private let bus: Bus
    private let server = DesktopBus()
    private let state: StatePaths
    private let live: LiveState
    private let roles: RunnerRoles
    private let port: Int
    private let loginShell: String
    private let items: () -> [Item]
    private var timer: DispatchSourceTimer?
    private var ticks = 0

    public init(bus: Bus, roles: RunnerRoles, useRoles: Bool, state: StatePaths, port: Int, loginShell: String,
                items: @escaping () -> [Item], willChange: @escaping () -> Void = {}) {
        self.bus = bus
        self.roles = roles
        self.state = state
        self.port = port
        self.loginShell = loginShell
        self.items = items
        roster = PaneRoster(bus: bus, willChange: willChange)
        launcher = PaneLauncher(roster: roster, roles: useRoles ? roles : nil, port: port, loginShell: loginShell)
        live = LiveState(url: state.liveFile)
        outside = OutsideRoute(switchFile: state.outsideSwitch, tokenFile: state.outsideTokenFile, port: port)
    }

    /// Look up the live terminal at delivery time. A retired view can have
    /// queued callbacks even after another pane has taken the same name.
    public func register(_ view: View, opening: PaneRoster.Opening, kind: HarnessKind,
                         unrestricted: Bool, unattended: Bool) -> (Item, String) {
        view.onExit = { [weak bus, weak view] _ in
            if let view, let name = bus?.name(of: view) { bus?.setState(name, .exited) }
        }
        view.onOwnerInput = { [weak bus, weak view] key in
            if let view, let name = bus?.name(of: view) { bus?.noteOwnerInput(name, key) }
        }
        let item = Item(name: opening.name, kind: kind, unrestricted: unrestricted, unattended: unattended,
                        view: view, issue: opening.issue, directory: opening.directory)
        let token = bus.add(name: opening.name, kind: kind, host: opening.host, unrestricted: unrestricted,
                            assignment: opening.issue?.assignment, io: view)
        return (item, token)
    }

    public func prepare(_ view: View, token: String, reopened: Bool, preview: Bool, dark: Bool,
                        update: (Int, PaneLauncher.Update) -> Void) async -> LaunchPlan? {
        guard let item = items().first(where: { $0.view === view }) else { return nil }
        return await launcher.prepare(view, pane: roster.saved(item), token: token, reopened: reopened,
                                      previewOnly: preview && item.kind.isAgent, dark: dark) { change in
            guard let index = items().firstIndex(where: { $0.view === view }) else { return }
            update(index, change)
        }
    }

    public func environment(_ plan: LaunchPlan, for view: View) -> [String] {
        let env = bus.launchEnvironment(plan, from: ProcessInfo.processInfo.environment) { [weak view] in
            view?.processID ?? 0
        }
        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }

    public func remove(_ item: Item, preservingPendingReads: Bool) {
        if !preservingPendingReads { roster.closed(item.name) }
        item.view.onExit = nil
        item.view.onOwnerInput = nil
        bus.remove(item.name)
        launcher.closed(item.view)
    }

    public func bind(reopen: @escaping (RunnerRoles.Binding, RunnerRoles.Target) -> Bool,
                     clearAttention: @escaping (Item) -> Void, changed: @escaping () -> Void,
                     save: @escaping () -> Void, attention: @escaping (String, Attention) -> Void) {
        roster.waiting = SavedPanes.load(state.panesFile)
        bus.record = BusRecord(directory: state.auditFolder)
        bus.record?.beginDesktop()
        roles.sessionForReview = { [weak bus] in bus?.sessionId($0.name) }
        roles.reopen = reopen
        roles.protectDelivery(on: bus)
        bus.onRunnerTurn = { [weak roles] name, data in roles?.report(data, from: name) }
        bus.cursorEvidence = [.claude, .codex]
        bus.onSession = save
        bus.onAttention = attention
        bus.onChange = { [weak self] in
            guard let self else { return }
            // Attention also changes in sessions without a Runner connection.
            let bindings: [RunnerRoles.Binding] = self.items().compactMap { item in
                guard let info = self.bus.info(item.name) else { return nil }
                if info.state == .running || info.state == .exited { clearAttention(item) }
                guard let target = item.runnerTarget, info.state != .exited else { return nil }
                return RunnerRoles.Binding(id: item.runnerPaneID, name: item.name, kind: item.kind, target: target,
                                           busy: self.bus.hasOpenTurn(item.name))
            }
            self.roles.activity(bindings)
            changed()
            self.live.changed { [weak self] in self?.bus.all ?? [] }
        }
        live.write([])
    }

    public func start(problem: @escaping (String) -> Void, refresh: @escaping () -> Void, tick: @escaping () -> Void = {}) {
        server.start(bus: bus, port: port, paths: state) { trouble in
            if let trouble { problem(trouble) } else { refresh() }
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bus.tick()
                tick()
                self.ticks += 1
                if self.ticks % 5 == 0, self.server.active { refresh() }
            }
        }
        timer.resume()
        self.timer = timer
    }

    public func refreshOutside(problem: String) -> String {
        let before = outside.problem
        outside.refresh()
        bus.outsideToken = outside.token
        func warning(_ why: String) -> String { "Sending from outside Dojo stays off: \(why)." }
        if let why = outside.problem, why != before { return warning(why) }
        if outside.problem == nil, let before, problem == warning(before) { return "" }
        return problem
    }

    /// Reconnecting replaces the terminal. Restore its grid position and map the old tab to the new identity.
    public func reconnect(_ item: Item, shown: Shown<ObjectIdentifier>, replace: (SavedPane) -> String?,
                          swap: (String, String) -> Void, show: (Shown<ObjectIdentifier>) -> Void) -> String? {
        guard let index = items().firstIndex(where: { $0.id == item.id }) else { return nil }
        return roster.reconnect(item) { pane in
            if let trouble = replace(pane) { return trouble }
            let panes = items()
            guard let last = panes.last, last.name == pane.name else { return "Pane was not restored." }
            for other in panes.dropFirst(index).dropLast().reversed() { swap(last.name, other.name) }
            show(shown == .pane(item.id) ? .pane(last.id) : shown)
            return nil
        }
    }

    public func save() {
        guard !roster.keepingList else { return }
        SavedPanes.save(roster.snapshot(items()), to: state.panesFile)
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        server.stop()
        bus.record?.endDesktop()
        live.remove()
        outside.off()
        bus.outsideToken = nil
    }

    public func move(_ binding: RunnerRoles.Binding, to target: RunnerRoles.Target,
                     start: @escaping (Int, View, String, LaunchPlan) -> Void) -> Bool {
        guard let item = items().first(where: { $0.runnerPaneID == binding.id }), item.name == binding.name,
              item.runnerTarget == binding.target, let session = bus.sessionId(item.name),
              bus.beginRunnerChange(item.name, session: session) else { return false }
        let terminal = item.view
        let previous = terminal.onExit
        terminal.onExit = { [weak self, weak terminal] _ in
            guard let self, let terminal else { return }
            terminal.onExit = previous
            let panes = self.items()
            guard let index = panes.firstIndex(where: { $0.view === terminal }) else { return }
            let current = panes[index]
            guard let token = self.bus.finishRunnerChange(current.name) else {
                self.bus.setState(current.name, .exited)
                return
            }
            self.bus.setModel(current.name, target.role.capitalized + " · " + target.model)
            let plan = Launcher.plan(kind: current.kind, paneName: current.name, host: nil, port: self.port,
                                     token: token, runnerModel: target.model, loginShell: self.loginShell,
                                     directory: current.directory, unrestricted: current.unrestricted, unattended: current.unattended,
                                     session: session, runnerURL: target.url, runnerRole: target.role, issue: current.issue)
            start(index, terminal, token, plan)
        }
        terminal.stopForMove()
        return true
    }
}
