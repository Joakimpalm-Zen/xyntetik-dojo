import AppKit
import BockaUI
import SwiftTerm
import XHSCore

/// The window's state: the panes, the bus and its HTTP server.
@MainActor
final class AppModel: NSObject, ObservableObject {
    struct StatePaths {
        let root: URL
        var runnerHome: URL { root.appendingPathComponent("runner") }
        var hostsFile: URL { root.appendingPathComponent("hosts") }
        var foldersFile: URL { root.appendingPathComponent("folders") }
        var panesFile: URL { root.appendingPathComponent("panes.json") }
        var unrestrictedFile: URL { root.appendingPathComponent("unrestricted") }
        var notificationsFile: URL { root.appendingPathComponent("notifications") }
        var relayFile: URL { root.appendingPathComponent("relay") }
        var auditFolder: URL { root.appendingPathComponent("audit") }
        var liveFile: URL { root.appendingPathComponent("live.json") }
        var outsideSwitch: URL { root.appendingPathComponent("outside") }
        var outsideTokenFile: URL { root.appendingPathComponent("outside-token") }
    }

    enum ServicePolicy {
        /// Normal app or `DOJO_SMOKE=1` process: manages tools (when non-smoke), HTTP server, and 1s timer.
        case app
        /// Isolated unit-test instance: never touches `~/.dojo`, never installs tools, never binds a listener.
        case test
        /// D40, `make stage` (DOJO_STAGE=1): a visible copy for the README's pictures, beside an open Dojo. The
        /// bus server, the timer and notifications run as in the app, on a state root and a port of its own.
        /// Nothing of the owner's moves: no tool copy into ~/.dojo, no "dojo install" (so no Codex entries and
        /// no agy plugin), and a Runner pane keeps its files under this root and raises no tray. Its panes run
        /// with the owner's own home and logins, and the shim already in ~/.dojo, read only.
        case stage
    }

    /// What the app does to the owner's tools: copies them into ~/.dojo, and runs "dojo install". A test
    /// passes its own, so that neither ever runs.
    struct Tools {
        var copy: () -> String?
        var install: (@escaping @Sendable (String?) -> Void) -> Void
        static let real = Tools(copy: { ToolInstall.copy() }, install: { ToolInstall.install(done: $0) })
    }

    static let shared = AppModel(stateRoot: Headless.state(), smoke: Headless.isRequested,
                                 policy: Headless.stageRequested ? .stage : .app)

    static func forTesting(stateRoot: URL) -> AppModel {
        AppModel(stateRoot: stateRoot, smoke: true, policy: .test)
    }

    struct Item: Identifiable {
        /// The pane's identity for the grid: the terminal view, which outlives a rename.
        var id: ObjectIdentifier { ObjectIdentifier(view) }
        var name: String
        let kind: HarnessKind
        /// Opened with "Skip permission prompts" ticked (D21.1). `Permissions.unrestricted` says whether
        /// the pane runs without prompts, which pi always does.
        let unrestricted: Bool
        let unattended: Bool
        let view: TerminalPane
        let runnerPaneID = UUID().uuidString.lowercased()
        var runnerTarget: RunnerRoles.Target? = nil
        var issue: IssueLink? = nil
        /// The start folder as given, empty for the home folder.
        let directory: String
        /// Reopened with no session to resume. The header says so: the harness clears the terminal when it draws.
        var startedFresh = false
    }

    @Published private(set) var items: [Item] = []
    /// The tab shown: nil for the overview (every agent pane in the grid), else one pane filling the window.
    /// What the window shows: every pane together, or one pane on its own tab.
    @Published private(set) var shown: Shown<ObjectIdentifier> = .all
    /// The plan's part of the window, made by Bocka's package: its own model, which this one only
    /// holds. The plan is the one `bocka use` chose, as in Bocka's own window. Nil in a test's model
    /// and in a smoke, since the plan a person chose is theirs and not a test's, unless a smoke names a
    /// folder to show (DOJO_SMOKE_PLAN).
    let plan: BockaUI.AppModel?
    /// The Runner tab, for the control program beside this app's own program. Nil: there is none,
    /// and the window has no such tab. Opening the tab and Refresh are passive. Manage is explicit.
    private let runnerRoles = RunnerRoles()
    let runnerTab: RunnerTab?
    /// The Runner tab's rows and whether a look is under way, as the tab has them, for the views.
    @Published private(set) var runnerRows: [RunnerControl.Line] = []
    @Published var runnerValues: [String: String] = [:]
    @Published private(set) var runnerGroups: [RunnerRoles.Group] = []
    @Published private(set) var runnerLooking = false
    @Published private(set) var runnerStatusLine: RunnerStatusLine?
    @Published private(set) var runnerStatusBusy = false
    /// The tabs before the panes' own: the plan's when there is a plan, the Runner's when there is a control
    /// program, then All.
    var fixedTabs: [Shown<ObjectIdentifier>] {
        var tabs: [Shown<ObjectIdentifier>] = []
        if plan != nil { tabs.append(.bocka) }
        if runnerTab != nil { tabs.append(.runner) }
        tabs.append(.all)
        return tabs
    }
    /// The strip of tabs, in its order.
    var tabStrip: [Shown<ObjectIdentifier>] { TabOrder.strip(fixedTabs, panes: agents.map(\.id)) }
    /// Problems the owner should see (bus port taken, tools not installed).
    @Published private(set) var problem = ""
    /// Bumped on every bus change so headers redraw.
    @Published private(set) var revision = 0
    /// The plus button's picker is open.
    @Published var picking = false
    /// The Runner log is open above the bottom strip (it opens while Runner starts, closes once it serves).
    @Published var runnerLogOpen = false
    /// Every pane's text size, changed by Cmd-plus, Cmd-minus and Cmd-0.
    @Published private(set) var fontSize: CGFloat = TerminalPane.defaultFont.pointSize
    /// Hosts used for remote panes, latest first (~/.dojo/hosts).
    @Published private(set) var recentHosts: [String] = []
    /// Start folders used before, latest first (~/.dojo/folders).
    @Published private(set) var recentFolders: [String] = []
    /// The harnesses the owner last opened with "Skip permission prompts" ticked (~/.dojo/unrestricted):
    /// the picker starts each that way. None on a fresh install (D21.1).
    @Published private(set) var unrestrictedKinds: Set<HarnessKind> = []
    /// What Runner serves on this Mac, empty when it does not answer; refreshed when the picker opens.
    @Published private(set) var runnerModel = ""
    /// Who answers on Runner's port: Runner, or another server of the owner's (llama-server, for one), which
    /// the pi panes use as it is and a Runner pane steps aside for. Empty when nothing answers.
    @Published private(set) var servedBy = ""
    /// Another server than Runner holds Runner's port.
    var foreignServer: Bool { !runnerModel.isEmpty && servedBy != "Runner" }
    /// The models the last Runner pane found to fit this Mac (~/.dojo/runner/fits), largest first.
    @Published private(set) var runnerFits: [RunnerFit] = []
    /// Optional local GGUF override (~/.dojo/runner/local or ~/.dojo/runner/local.saved).
    @Published private(set) var runnerLocal: RunnerLocalOverride?
    /// What the picker says about an override in place, and whether it stops Runner (D78).
    @Published private(set) var runnerLocalNote: RunnerLocalOverride.Note?
    /// The model the owner chose for Runner panes (~/.dojo/runner/model), empty for the largest that fits.
    @Published private(set) var runnerChoice = ""
    /// Optional context override (~/.dojo/runner/context), empty for Auto.
    @Published private(set) var runnerContext = ""

    /// Panes with a prompt or a finished turn the owner has not viewed. The Dock badge counts them.
    @Published private(set) var unseen: Set<ObjectIdentifier> = [] {
        didSet { NSApp.dockTile.badgeLabel = unseen.isEmpty ? nil : String(unseen.count) }
    }
    /// What a smoke would have notified, in place of notifying.
    private var smokeNotified: [String] = []
    private lazy var notifier: Notifier = {
        let notifier = Notifier(record: state.notificationsFile)
        notifier.onOpen = { [weak self] pane in self?.open(pane) }
        return notifier
    }()
    /// Saved panes not opened yet, offered until they reopen or the owner dismisses them.
    @Published private(set) var lastPanes: [SavedPane] = []
    private var reopenProblem = ""
    /// Saved read grants whose owner is open but whose target is still waiting to reopen.
    private var pendingReads: [String: Set<String>] = [:]
    /// Set while quitting: the panes close, and the list of them must outlive that.
    private var keepingList = false
    private var piFlagCheck: Task<Bool, Never>?
    /// The pane that has the keys, nil when none has.
    @Published private(set) var focusedPane: ObjectIdentifier?
    private var focusWatch: NSKeyValueObservation?
    private weak var mainWindow: NSWindow?
    private var restoreWatch: NSObjectProtocol?
    private var statusWindowWatches: [NSObjectProtocol] = []
    /// The pane that should hold the keys. A move between the grid and a tab drops them, at a moment SwiftUI
    /// picks, so this pane takes them back when it lands.
    private weak var keyPane: TerminalPane? { didSet { dimPanes(); syncRunnerStatusScope() } }

    let bus = Bus()
    let port: Int
    let smoke: Bool
    let state: StatePaths
    private let policy: ServicePolicy
    private let loginShell: String
    private var tokens: [String: String] = [:]
    private var remoteShells: [String: RemoteShell] = [:]
    /// Each remote pane's end of its own forward to the bus.
    private var remotePorts: [ObjectIdentifier: Int] = [:]
    /// D12: the port on this Mac where a remote Runner pane's forward brings its host's Runner.
    private var runnerForwards: [ObjectIdentifier: Int] = [:]
    private var server: BusServer?
    private var timer: Timer?
    private lazy var powerHold: PowerHold? = (smoke || policy == .test) ? nil : PowerHold()
    /// D15: ~/.dojo/live.json (a smoke's or test's goes in its isolated folder).
    let live: LiveState
    /// D15 (b): sending from outside Dojo, while the owner's ~/.dojo/outside is there (Outside).
    private(set) lazy var outside = OutsideRoute(switchFile: state.outsideSwitch, tokenFile: state.outsideTokenFile, port: port)

    init(stateRoot: URL, smoke: Bool = Headless.isRequested, policy: ServicePolicy = .app, port given: Int? = nil,
         tools: Tools = .real, runnerBeside program: URL? = RunnerControl.ownProgram()) {
        let env = ProcessInfo.processInfo.environment
        // DOJO_PORT must be a port; anything else is said and the default used. A test gives its own.
        let wanted = given ?? env["DOJO_PORT"].flatMap { Int($0) }
        port = wanted.flatMap { (1...65535).contains($0) ? $0 : nil } ?? Launcher.defaultPort
        self.smoke = smoke
        self.policy = policy
        if case .app = policy {
            let named = env["DOJO_SMOKE_PLAN"].flatMap { $0.isEmpty ? nil : $0 }
            plan = smoke ? named.map { BockaUI.AppModel(plan: $0) } : BockaUI.AppModel(plan: nil)
        } else {
            plan = nil
        }
        self.state = StatePaths(root: stateRoot)
        self.live = LiveState(url: self.state.liveFile)
        loginShell = AppModel.userShell()
        // Making it asks nothing: see `show`.
        runnerTab = RunnerTab(beside: program, roles: policy == .app && !smoke ? runnerRoles : nil)
        super.init()
        runnerTab?.onChange = { [weak self] in
            guard let self, let tab = self.runnerTab else { return }
            self.runnerRows = tab.rows
            self.runnerValues = [:]
            self.runnerGroups = tab.groups
            self.runnerLooking = tab.looking
        }
        if let wanted, wanted != port { problem = "DOJO_PORT is \(wanted); a port is 1 to 65535. Using \(port)." }
        // The tools (and the move from ~/.xhs) come first, so the recent lists are read from the right folder.
        if policy == .app, !smoke, let trouble = tools.copy() {
            problem = trouble
        }
        recentHosts = RecentHosts.load(state.hostsFile)
        recentFolders = RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder)
        unrestrictedKinds = Permissions.remembered(state.unrestrictedFile)
        lastPanes = SavedPanes.load(state.panesFile)
        // D21.2: one line per bus operation, in the app's own folder (a smoke's/test's is an isolated one).
        bus.record = BusRecord(directory: state.auditFolder)
        runnerRoles.sessionForReview = { [weak self] binding in self?.bus.sessionId(binding.name) }
        runnerRoles.reopen = { [weak self] binding, next in self?.moveSession(binding, to: next) ?? false }
        runnerRoles.protectDelivery(on: bus)
        if policy == .app, !smoke {
            runnerRoles.onStatusLine = { [weak self] line in
                guard let self else { return }
                self.runnerStatusLine = line
                self.runnerStatusBusy = self.runnerRoles.statusActionBusy
            }
        }
        bus.onRunnerTurn = { [weak self] name, data in self?.runnerRoles.report(data, from: name) }
        bus.onChange = { [weak self] in
            guard let self else { return }
            self.revision &+= 1
            self.syncPowerHold()
            self.runnerRoles.activity(self.items.compactMap { item in
                guard let target = item.runnerTarget, let info = self.bus.info(item.name), info.state != .exited else { return nil }
                return RunnerRoles.Binding(id: item.runnerPaneID, name: item.name, kind: item.kind, target: target,
                                           busy: self.bus.hasOpenTurn(item.name))
            })
            self.syncRunnerStatusScope()
            // D15: the panes as a file other tools can read (LiveState), at most once a second.
            self.live.changed { [weak self] in self?.bus.all ?? [] }
        }
        live.write([])
        bus.onSession = { [weak self] in self?.savePanes() }
        bus.onAttention = { [weak self] name, attention in self?.attend(name, attention) }
        guard policy != .test else { return }
        startServer()
        // "dojo install" once the bus is up, off the main thread (D39)
        if policy == .app, !smoke {
            bus.followClaims()
            tools.install { [weak self] trouble in
                MainActor.assumeIsolated {
                    if let trouble { self?.problem = trouble }
                }
            }
        }
        refreshOutside()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bus.tick()
                self.ticks += 1
                if self.ticks % 5 == 0 {
                    self.fillRunnerHeader()
                    self.refreshOutside()
                }
            }
        }
    }

    /// Stops timers/listeners, closes every pane, and removes `live.json` when a test finishes.
    func stopForTesting() {
        clearStatusWindowWatches()
        timer?.invalidate()
        timer = nil
        for name in items.map(\.name) { close(name) }
        server?.stop()
        server = nil
        live.remove()
    }

    private var ticks = 0

    /// The panes with a tab each, in grid order: every pane but Runner, which has the strip at the bottom.
    var agents: [Item] { items.filter { $0.kind != .runner } }

    /// Shows a pane's tab, or the overview for nil, and gives that pane the keys.
    func show(tab id: ObjectIdentifier?) {
        show(id.map { Shown.pane($0) } ?? Shown.all)
    }

    /// Shows a tab of the strip and gives its pane the keys. A tab the strip does not have shows All.
    func show(_ tab: Shown<ObjectIdentifier>) {
        shown = tabStrip.contains(tab) ? tab : .all
        defer { syncRunnerStatusScope() }
        if shown == .bocka {
            // The keys leave the panes: with nothing that is shown holding them, they are the plan's
            // (its own rule), until a click gives them to something.
            mainWindow?.makeFirstResponder(nil)
            return
        }
        if shown == .runner {
            // The keys leave the panes here too, and the tab looks: this and Refresh are all that ask.
            mainWindow?.makeFirstResponder(nil)
            runnerTab?.look()
            return
        }
        // Coming back from the plan's tab no pane holds the keys: the one that had them takes them again.
        let focus = shown.pane.flatMap { id in agents.first { $0.id == id }?.view }
            ?? agents.first { $0.view.window?.firstResponder === $0.view }?.view
            ?? keyPane
        if let focus { give(keys: focus) }
    }

    /// Gives a pane the keys: now if it is in the window, else when it lands there.
    private func give(keys view: TerminalPane) {
        keyPane = view
        view.window?.makeFirstResponder(view)
    }

    /// Every pane but the one with the keys is dimmed. While the keys are in a field for a moment, a rename
    /// say, the pane that had them stays lit, so the grid does not flash.
    private func dimPanes() {
        for item in items { item.view.dimmed = keyPane != nil && item.view !== keyPane }
    }

    /// Keeps `focusedPane` true to the window. SwiftTerm closes its responder methods to subclasses, so the
    /// window is the one to ask.
    func watchFocus(of window: NSWindow) {
        clearStatusWindowWatches()
        mainWindow = window
        syncRunnerStatusWindowVisibility()
        let center = NotificationCenter.default
        // Restoring a minimized window does not activate the app, which was active all along.
        restoreWatch = center.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: window, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.markSeen()
                self?.syncRunnerStatusWindowVisibility()
            }
        }
        statusWindowWatches = [
            // A window can first become visible after the focus observer is installed.
            center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncRunnerStatusWindowVisibility() }
            },
            center.addObserver(forName: NSWindow.didMiniaturizeNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncRunnerStatusWindowVisibility() }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.runnerRoles.setStatusLineVisible(false) }
            },
            center.addObserver(forName: NSApplication.didHideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncRunnerStatusWindowVisibility() }
            },
            center.addObserver(forName: NSApplication.didUnhideNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncRunnerStatusWindowVisibility() }
            },
        ]
        focusWatch = window.observe(\.firstResponder, options: [.initial]) { [weak self] window, _ in
            MainActor.assumeIsolated {
                let pane = window.firstResponder as? TerminalPane
                self?.focusedPane = pane.map(ObjectIdentifier.init)
                if let pane { self?.keyPane = pane }
                self?.syncRunnerStatusScope()
                self?.markSeen()
            }
        }
    }

    private func clearStatusWindowWatches() {
        let center = NotificationCenter.default
        if let restoreWatch {
            center.removeObserver(restoreWatch)
            self.restoreWatch = nil
        }
        for token in statusWindowWatches { center.removeObserver(token) }
        statusWindowWatches = []
    }

    private func syncRunnerStatusWindowVisibility() {
        guard policy == .app, !smoke, runnerTab != nil else { return }
        let visible = (mainWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false) && !NSApp.isHidden
        runnerRoles.setStatusLineVisible(visible)
    }

    private func syncRunnerStatusScope() {
        guard policy == .app, !smoke else { return }
        let focus = focusedPane ?? keyPane.map(ObjectIdentifier.init)
        let panes = agents.map { item -> (id: ObjectIdentifier, live: Bool, target: RunnerRoles.Target?) in
            (item.id, bus.info(item.name)?.state != .exited, item.runnerTarget)
        }
        runnerRoles.setStatusFocus(RunnerStatusLine.focusTarget(shown: shown, focusedPane: focus, panes: panes))
    }

    func openRunnerFromStatusLine() {
        guard runnerTab != nil else { return }
        if shown != .runner { show(.runner) }
    }

    func triggerRunnerStatusAction() {
        guard let action = runnerStatusLine?.action, !runnerStatusBusy else { return }
        Task { [weak self] in
            if let trouble = await self?.runnerRoles.perform(action), !trouble.isEmpty {
                self?.problem = trouble
            }
        }
    }

    /// D80: Cmd-Return, for the pane with the keys. Never from behind the picker.
    func sendNow() {
        guard !picking, let pane = items.first(where: { ObjectIdentifier($0.view) == focusedPane }) else { return }
        sentNow = pane.name
        bus.sendNow(pane.name)
    }

    /// The pane the last Cmd-Return was for; the smoke reads it.
    private(set) var sentNow: String?

    // MARK: what needs the owner

    /// A smoke is never in front, and stands in for an owner who is.
    private var ownerInFront: Bool {
        smoke || Seen.inFront(active: NSApp.isActive, windowOnScreen: mainWindow.map { $0.isVisible && !$0.isMiniaturized } ?? false)
    }

    /// The pane finished a turn the owner has not viewed. A pane at a prompt has the ring instead.
    func finishedUnseen(_ item: Item) -> Bool {
        unseen.contains(item.id) && bus.info(item.name)?.state == .idle
    }

    /// Panes at a prompt, for the count on the All tab.
    var waiting: Int { agents.filter { bus.info($0.name)?.state == .prompt }.count }

    private func attend(_ name: String, _ attention: Attention) {
        guard let item = items.first(where: { $0.name == name }) else { return }
        if !Seen.viewed(active: ownerInFront, keys: focusedPane, pane: item.id) { unseen.insert(item.id) }
        guard Seen.notifies(active: ownerInFront, shown: shown, pane: item.id) else { return }
        if smoke || policy == .test { smokeNotified.append("\(name) \(attention.rawValue)") } else { notifier.post(pane: name, attention) }
    }

    /// The pane with the keys is viewed, once the owner is in front.
    func markSeen() {
        guard ownerInFront, let focusedPane, unseen.contains(focusedPane) else { return }
        unseen.remove(focusedPane)
    }

    /// Starts listening for clicks on notifications, also those from before a relaunch, and records what
    /// macOS allows the app (D23).
    func startNotifying() {
        guard policy != .test else { return }
        _ = notifier
    }

    /// A click on a notification: the app in front, on that pane's tab.
    private func open(_ name: String) {
        NSApp.activate(ignoringOtherApps: true)
        if let item = agents.first(where: { $0.name == name }) { show(tab: item.id) }
    }

    /// The next tab (Cmd-Shift-]) or the previous (Cmd-Shift-[), through the overview.
    func stepTab(_ step: Int) {
        show(TabOrder.step(step > 0 ? 1 : -1, from: shown, in: tabStrip))
    }

    /// This Mac's Runner pane that is starting or serving, if any: the newest, since a stopped one may still be open.
    var runnerPane: Bus.Info? { runnerPane(host: "") }

    /// The Runner pane starting or serving on `host` ("" for this Mac). One a machine (D12).
    func runnerPane(host: String) -> Bus.Info? {
        bus.all.last { $0.kind == .runner && $0.host == host && $0.state != .exited }
    }

    /// Where this Mac reaches a Runner pane's server: its own 8080, or a remote pane's forward (D12).
    func runnerURL(of pane: Bus.Info) -> String? {
        guard !pane.host.isEmpty else { return Launcher.runnerURL }
        guard let item = items.first(where: { $0.name == pane.name }), let port = runnerForwards[item.id] else { return nil }
        return Launcher.runnerURL(forward: port)
    }

    /// A Runner pane shows the model it serves once its server answers, each at its own URL.
    private func fillRunnerHeader() {
        let waiting = bus.all.filter { $0.kind == .runner && $0.state == .running && ($0.model.isEmpty || $0.model.hasPrefix("fetching ")) }
        guard !waiting.isEmpty else { return }
        for pane in waiting {
            guard let url = runnerURL(of: pane) else { continue }
            Task {
                guard let served = await Launcher.fetchServed(at: url) else { return }
                bus.setModel(pane.name, served.model)
                if pane.host.isEmpty {
                    runnerModel = served.model
                    servedBy = served.serverName
                }
            }
        }
    }

    /// The Runner a pi pane on this Mac uses: this Mac's own when it answers, else a remote Runner pane that
    /// serves, through its forward (D12). nil: no Runner answers.
    private func runnerForLocalPi() async -> (url: String, model: String)? {
        if let model = await Launcher.fetchRunnerModel() { return (Launcher.runnerURL, model) }
        for pane in bus.all.reversed() where pane.kind == .runner && !pane.host.isEmpty && pane.state == .running {
            guard let url = runnerURL(of: pane), let model = await Launcher.fetchRunnerModel(at: url) else { continue }
            return (url, model)
        }
        return nil
    }

    var allRunnerModels: [RunnerFit] {
        if let local = runnerLocal { return [local.asFit] + runnerFits }
        return runnerFits
    }

    /// Asks Runner what it serves and reads what the start script found to fit, for the picker.
    func refreshRunner() {
        runnerFits = RunnerFit.parse((try? String(contentsOf: state.runnerHome.appendingPathComponent("fits"), encoding: .utf8)) ?? "")
        runnerLocal = RunnerLocalOverride.load(in: state.runnerHome)
        runnerLocalNote = RunnerLocalOverride.note(in: state.runnerHome)
        runnerChoice = ((try? String(contentsOf: state.runnerHome.appendingPathComponent("model"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        runnerContext = RunnerContext.load(state.runnerHome.appendingPathComponent("context"))
        Task {
            let served = await Launcher.fetchServed()
            runnerModel = served?.model ?? ""
            servedBy = served?.serverName ?? ""
        }
    }

    /// Selects `spelling` in the picker (remembers it for Start/Restart Runner; parks or restores local override).
    func chooseRunnerModel(_ spelling: String) {
        try? FileManager.default.createDirectory(at: state.runnerHome, withIntermediateDirectories: true)
        if spelling == RunnerLocalOverride.spelling {
            RunnerLocalOverride.setActive(true, in: state.runnerHome)
        } else {
            RunnerLocalOverride.setActive(false, in: state.runnerHome)
            try? (spelling + "\n").write(to: state.runnerHome.appendingPathComponent("model"), atomically: true, encoding: .utf8)
            runnerChoice = spelling
        }
        runnerLocal = RunnerLocalOverride.load(in: state.runnerHome)
        runnerLocalNote = RunnerLocalOverride.note(in: state.runnerHome)
    }

    /// Selects a Runner context override (empty string restores Auto).
    func chooseRunnerContext(_ context: String) {
        RunnerContext.save(context, to: state.runnerHome.appendingPathComponent("context"))
        runnerContext = RunnerContext.load(state.runnerHome.appendingPathComponent("context"))
    }

    /// Starts Runner, or replaces the local Runner pane already up with a fresh one.
    func startOrRestartLocalRunner() -> String? {
        if let pane = runnerPane { close(pane.name) }
        return addPane(kind: .runner, host: "", name: "")
    }

    // MARK: panes

    private func takenPaneNames(excludingLive: Set<String> = [], claiming saved: String? = nil) -> Set<String> {
        var pending = lastPanes
        if let saved, let index = pending.firstIndex(where: { $0.name == saved }) { pending.remove(at: index) }
        return Set(bus.names.filter { !excludingLive.contains($0) } + pending.map(\.name))
    }

    private func paneNameProblem(_ name: String, excludingLive: Set<String> = [],
                                 claiming saved: String? = nil) -> String? {
        guard PaneNames.isValid(name) else { return PaneNames.rule }
        guard takenPaneNames(excludingLive: excludingLive, claiming: saved).contains(name) else { return nil }
        return bus.names.contains(name) && !excludingLive.contains(name) ? "\(name) is already open."
            : "Reopen or dismiss the saved pane named \(name) first."
    }

    /// Adds a pane and starts its harness. Returns a message for the picker when the input is not usable.
    func startWorker() {
        guard let plan, let item = BockaHost.selectedItem(plan) else {
            problem = "Select a Bocka item first."
            return
        }
        let picker = NSOpenPanel()
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.message = "Choose the checkout for \(item.id)"
        picker.prompt = "Start Deshi"
        if let path = IssueLink.suggest(repos: item.repos, recent: recentFolders) {
            picker.directoryURL = URL(fileURLWithPath: path)
        }
        guard picker.runModal() == .OK, let url = picker.url else { return }
        guard BockaHost.selectedItem(plan) == item else { problem = "The selected plan item changed."; return }
        let link = IssueLink(id: item.id, store: item.store)
        if let error = addPane(kind: .deshi, host: "", name: "", directory: url.path, issue: link) {
            problem = error
        } else if let last = items.last {
            problem = ""
            show(.pane(last.id))
        }
    }

    func revealIssue(_ link: IssueLink) {
        show(.bocka)
        if let plan, BockaHost.reveal(plan, id: link.id, store: link.store) { problem = "" }
        else { problem = "Open the original Bocka plan for \(link.id). The item is unavailable here." }
    }

    /// `directory` is the start folder: on this Mac it must exist (~ is expanded); on a host it is passed as typed.
    @discardableResult
    func addPane(kind: HarnessKind, host rawHost: String, name rawName: String, directory rawDirectory: String = "", unrestricted: Bool = false, unattended: Bool = false,
                 session: String? = nil, reopened: Bool = false, issue: IssueLink? = nil) -> String? {
        addPane(kind: kind, host: rawHost, name: rawName, directory: rawDirectory, unrestricted: unrestricted, unattended: unattended,
                session: session, reopened: reopened, claiming: nil, issue: issue)
    }

    private func addPane(kind: HarnessKind, host rawHost: String, name rawName: String, directory rawDirectory: String,
                         unrestricted: Bool, unattended: Bool = false, session: String?, reopened: Bool, claiming saved: String?, issue: IssueLink? = nil) -> String? {
        let (unrestricted, unattended) = Permissions.launchModes(kind, unrestricted: unrestricted, unattended: unattended)
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        if let issue, !issue.valid || !host.isEmpty || kind != .deshi { return "Invalid plan link for this pane." }
        if !host.isEmpty, !Hosts.isValid(host) {
            return "Host is an ssh destination such as box or user@box."
        }
        if kind == .runner, let pane = runnerPane(host: host) {
            return "Runner is already \(pane.state == .running ? "serving" : "starting") in \(pane.name)"
                + (host.isEmpty ? "." : " on \(host).")
        }
        if kind == .runner, host.isEmpty, foreignServer {
            return "\(servedBy) is serving \(runnerModel) on 127.0.0.1:8080; the pi panes use it. Stop it to let Runner serve."
        }
        // Plan a stopped Runner's replacement, but validate before closing anything.
        let replacing = kind == .runner ? items.filter {
            $0.kind == .runner && bus.info($0.name)?.state == .exited && bus.info($0.name)?.host == host
        }.map(\.name) : []
        var directory = rawDirectory.trimmingCharacters(in: .whitespaces)
        if host.isEmpty, !directory.isEmpty {
            directory = (directory as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
                return "No folder at \(directory)."
            }
        }
        var name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
        if name.isEmpty {
            name = PaneNames.next(for: kind, taken: takenPaneNames(excludingLive: Set(replacing), claiming: saved))
        }
        if let problem = paneNameProblem(name, excludingLive: Set(replacing), claiming: saved) { return problem }
        for name in replacing { close(name) }
        let view = TerminalPane(name: name)
        if fontSize != TerminalPane.defaultFont.pointSize { view.setTextSize(fontSize) }
        view.onExit = { [weak self, weak view] _ in if let view { self?.bus.setState(view.paneName, .exited) } }
        view.onLanded = { [weak self, weak view] in
            // It may land before the pane it replaces has left. A rename field that has the keys keeps them.
            guard let view, self?.keyPane === view, let window = view.window, !(window.firstResponder is NSText) else { return }
            window.makeFirstResponder(view)
        }
        // The bus holds relayed messages while the owner types in the pane and while unsent text sits there.
        view.onOwnerInput = { [weak self, weak view] key in if let view { self?.bus.noteOwnerInput(view.paneName, key) } }
        view.imagePaste = ImagePaste.of(kind, host: host)
        let token = bus.add(name: name, kind: kind, host: host, unrestricted: unrestricted, io: view)
        tokens[name] = token
        if !host.isEmpty { recentHosts = RecentHosts.remember(host, in: state.hostsFile) }
        if !directory.isEmpty { recentFolders = RecentHosts.remember(directory, in: state.foldersFile, valid: RecentHosts.isFolder) }
        items.append(Item(name: name, kind: kind, unrestricted: unrestricted, unattended: unattended, view: view, issue: issue, directory: directory))
        syncPowerHold()
        if let session { bus.setSession(name, session) }
        if let saved, let index = lastPanes.firstIndex(where: { $0.name == saved }) { lastPanes.remove(at: index) }
        savePanes()
        Task { await launch(view, kind: kind, host: host, token: token, directory: directory, unrestricted: unrestricted, unattended: unattended, saved: session, reopened: reopened) }
        give(keys: view)
        return nil
    }

    private func moveSession(_ binding: RunnerRoles.Binding, to target: RunnerRoles.Target) -> Bool {
        guard let item = items.first(where: { $0.runnerPaneID == binding.id }), item.name == binding.name,
              item.runnerTarget == binding.target, let session = bus.sessionId(item.name),
              tokens[item.name] != nil, bus.beginRunnerChange(item.name, session: session) else { return false }
        let terminal = item.view
        let previous = terminal.onExit
        terminal.onExit = { [weak self, weak terminal] _ in
            guard let self, let terminal, let index = self.items.firstIndex(where: { $0.view === terminal }) else { return }
            terminal.onExit = previous
            let current = self.items[index]
            guard let token = self.tokens[current.name] else {
                self.bus.finishRunnerChange(current.name)
                self.bus.setState(current.name, .exited)
                return
            }
            self.items[index].runnerTarget = target
            self.syncRunnerStatusScope()
            self.bus.setModel(current.name, target.role.capitalized + " · " + target.model)
            self.bus.finishRunnerChange(current.name)
            let plan = Launcher.plan(kind: current.kind, paneName: current.name, host: nil, port: self.port,
                                     token: token, runnerModel: target.model, loginShell: self.loginShell,
                                     directory: current.directory, unrestricted: current.unrestricted, unattended: current.unattended,
                                     session: session, runnerURL: target.url, runnerRole: target.role, issue: current.issue)
            self.start(terminal, plan)
        }
        terminal.terminate()
        return true
    }

    private func launch(_ view: TerminalPane, kind: HarnessKind, host: String, token: String, directory: String, unrestricted: Bool, unattended: Bool,
                        saved: String?, reopened: Bool) async {
        var session = saved
        if kind == .pi {
            // Claude Code and Codex report their session through hooks; a pi that can take one is given it.
            let listed = host.isEmpty ? await piListsSession() : false
            guard items.contains(where: { $0.view === view }) else { return }
            session = Launcher.piSession(saved: saved, host: host, listed: listed, newId: UUID().uuidString.lowercased())
            bus.setSession(view.paneName, session)
            savePanes()
        } else if kind == .deshi {
            session = saved ?? UUID().uuidString.lowercased()
            bus.setSession(view.paneName, session)
            savePanes()
        }
        if Launcher.startsFresh(kind: kind, reopened: reopened, saved: saved, session: session),
           let index = items.firstIndex(where: { $0.view === view }) {
            items[index].startedFresh = true
        }
        // A smoke starts no coding agent: what it checks of these panes is their header.
        if smoke, HarnessKind.pickable.contains(kind) { return }
        var model: String?
        var piRunnerURL: String?
        var runnerRole: String?
        if kind.usesRunner, host.isEmpty {
            let open = { self.items.contains(where: { $0.view === view }) }
            let choice: RunnerRoles.Choice = policy == .app
                ? await runnerRoles.resolve(kind, stillOpen: open, loading: { self.bus.setModel(view.paneName, $0) })
                : .legacy
            guard open() else { return }
            switch choice {
            case .legacy:
                let runner = await runnerForLocalPi()
                guard open() else { return }
                guard let runner else {
                    bus.setModel(view.paneName, "Runner offline")
                    start(view, Launcher.runnerOfflinePlan(kind: kind))
                    return
                }
                model = runner.model
                if runner.url != Launcher.runnerURL { piRunnerURL = runner.url }
                bus.setModel(view.paneName, runner.model)
            case .blocked(let why):
                bus.setModel(view.paneName, "Runner unavailable")
                start(view, Launcher.runnerRoleError(why))
                return
            case .selected(let target):
                if let index = items.firstIndex(where: { $0.view === view }) {
                    items[index].runnerTarget = target
                    syncRunnerStatusScope()
                }
                runnerRole = target.role
                model = target.model
                piRunnerURL = target.url
                bus.setModel(view.paneName, target.role.capitalized + " · " + target.model)
            }
        }
        // A local-runner pane on a host with a Dojo Runner pane uses that Runner, on Dojo's port there (D12); without
        // one it uses the host's own 8080, as before.
        if kind.usesRunner, !host.isEmpty, runnerPane(host: host) != nil { piRunnerURL = Launcher.hostRunnerURL }
        // A remote host is asked which shell it runs commands in: cmd.exe (Windows) or a POSIX shell.
        var remoteShell = RemoteShell.posix
        var msysBash: String?
        var note: String?
        if !host.isEmpty {
            (remoteShell, msysBash, note) = await Launcher.probeRemoteShell(host: host)
            remoteShells[view.paneName] = remoteShell
        }
        guard items.contains(where: { $0.view === view }) else { return }
        var remotePort: Int?
        if !host.isEmpty {
            remotePort = Launcher.remotePort(taken: Set(remotePorts.values))
            remotePorts[ObjectIdentifier(view)] = remotePort
        }
        var runnerForward: Int?
        if kind == .runner, !host.isEmpty {
            guard let free = Launcher.runnerForwardPort(taken: Set(runnerForwards.values)) else {
                view.feed(text: "No port in \(Launcher.runnerForwardPorts) is free on this Mac for this host's Runner.\r\n")
                return
            }
            runnerForward = free
            runnerForwards[ObjectIdentifier(view)] = free
        }
        if let note { view.feed(text: note + "\r\n\r\n") }
        start(view, Launcher.plan(kind: kind, paneName: view.paneName, host: host.isEmpty ? nil : host, port: port,
                                  token: token, runnerModel: model, loginShell: loginShell, remoteShell: remoteShell,
                                  directory: directory, unrestricted: unrestricted, unattended: unattended, remotePort: remotePort, session: session,
                                  runnerForward: runnerForward, runnerURL: piRunnerURL, runnerRole: runnerRole, msysBash: msysBash,
                                  runnerHome: state.runnerHome.path, runnerTray: policy != .stage,
                                  issue: items.first { $0.view === view }?.issue))
    }

    private func start(_ view: TerminalPane, _ plan: LaunchPlan) {
        let env = Launcher.paneEnvironment(from: ProcessInfo.processInfo.environment, adding: plan.environment)
        view.startProcess(executable: plan.executable, args: plan.args,
                          environment: env.map { "\($0.key)=\($0.value)" }.sorted(),
                          execName: nil, currentDirectory: plan.directory ?? NSHomeDirectory())
    }

    /// Renames a pane. Returns a message for the header when the name is not usable.
    func rename(_ name: String, to rawNew: String) -> String? {
        let new = rawNew.trimmingCharacters(in: .whitespaces).lowercased()
        guard let index = items.firstIndex(where: { $0.name == name }) else { return "no pane named '\(name)'" }
        if let problem = paneNameProblem(new, excludingLive: [name]) { return problem }
        if let problem = bus.rename(name, to: new) { return problem }
        tokens[new] = tokens.removeValue(forKey: name)
        remoteShells[new] = remoteShells.removeValue(forKey: name)
        items[index].name = new
        items[index].view.paneName = new
        pendingReads[new] = pendingReads.removeValue(forKey: name)
        mapPendingReadTargets { $0 == name ? new : $0 }
        savePanes()
        return nil
    }

    /// Changes every pane's text size by `step` points, within 8 and 24; nil resets to the default.
    func zoom(_ step: CGFloat?) {
        fontSize = step.map { min(24, max(8, fontSize + $0)) } ?? TerminalPane.defaultFont.pointSize
        for item in items { item.view.setTextSize(fontSize) }
    }

    /// Swaps two panes' places in the grid.
    func swap(_ a: String, with b: String) {
        guard a != b, let i = items.firstIndex(where: { $0.name == a }), let j = items.firstIndex(where: { $0.name == b }) else { return }
        // Re-parenting drops the first responder; give it back to the pane that had it.
        let focused = items.first { $0.view.window?.firstResponder === $0.view }?.view
        items.swapAt(i, j)
        if let focused { give(keys: focused) }
    }

    func close(_ name: String, preservingPendingReads: Bool = false) {
        guard let item = items.first(where: { $0.name == name }) else { return }
        if !preservingPendingReads { discardPendingReads(for: name) }
        // Re-parenting the grid drops the first responder; give it back to the pane that had it.
        var focused = items.first { $0.view !== item.view && $0.view.window?.firstResponder === $0.view }?.view
        let hadKeys = item.view.window?.firstResponder === item.view
        let place = agents.firstIndex { $0.id == item.id }
        item.view.onExit = nil
        item.view.terminate()
        bus.remove(name)
        unseen.remove(item.id)
        remotePorts[item.id] = nil
        runnerForwards[item.id] = nil
        tokens[name] = nil
        remoteShells[name] = nil
        items.removeAll { $0.name == name }
        syncPowerHold()
        // Its tab goes with it; the overview shows what is left.
        if shown == .pane(item.id) { shown = .all }
        // The keys go to the pane in its place, or the next key would reach no pane at all.
        if hadKeys, let place, let heir = TabOrder.heir(of: place, among: agents.count) { focused = agents[heir].view }
        if let focused { give(keys: focused) }
        syncRunnerStatusScope()
        savePanes()
    }

    /// Panes whose harness is still running, for the quit confirmation.
    var livePanes: Int {
        items.filter { bus.info($0.name)?.state != .exited }.count
    }

    /// Quitting, and the end of a smoke. The list stays: this is what the next launch offers to reopen.
    func closeAll() {
        clearStatusWindowWatches()
        // A look at the Runner control plane that is under way is given up, which ends the program it asked.
        runnerTab?.giveUp()
        runnerRoles.quit()
        timer?.invalidate()
        timer = nil
        keepingList = true
        for item in items { close(item.name) }
        keepingList = false
        server?.stop()
        server = nil
        powerHold?.release()
        live.remove()
        outside.off()
        bus.outsideToken = nil
    }

    private func syncPowerHold() {
        powerHold?.update(states: items.map { bus.info($0.name)?.state ?? .starting })
    }

    /// The owner switched the outside route on or off: the token file and the bus follow within seconds.
    func refreshOutside() {
        let before = outside.problem
        outside.refresh()
        bus.outsideToken = outside.token
        if let why = outside.problem {
            if why != before { problem = "Sending from outside Dojo stays off: \(why)." }
        } else if let before, problem == "Sending from outside Dojo stays off: \(before)." {
            problem = ""
        }
    }

    // MARK: reopening

    /// Whether the local pi knows --session-id, asked once per run.
    private func piListsSession() async -> Bool {
        let shell = loginShell
        let check = piFlagCheck ?? Task { await Launcher.helpLists("--session-id", command: "pi --help", loginShell: shell) }
        piFlagCheck = check
        return await check.value
    }

    private func savePanes() {
        guard !keepingList else { return }
        let live = Set(items.map(\.name)), pending = Set(lastPanes.map(\.name))
        pendingReads = pendingReads.reduce(into: [:]) { kept, entry in
            let targets = entry.value.intersection(pending)
            if live.contains(entry.key), !targets.isEmpty { kept[entry.key] = targets }
        }
        let opened = items.map { item in
            SavedPane(kind: item.kind, host: bus.info(item.name)?.host ?? "", directory: item.directory, name: item.name,
                      unrestricted: item.unrestricted, unattended: item.unattended, session: bus.sessionId(item.name),
                      coordinator: bus.coordinatorName == item.name,
                      mayRead: Set(bus.info(item.name)?.reads ?? []).union(pendingReads[item.name] ?? []).sorted(), issue: item.issue)
        }
        SavedPanes.save(opened + lastPanes, to: state.panesFile)
    }

    /// The saved-pane button. Nothing reopens by itself. The coordinator mark and the read grants
    /// come back once every pane is open, since a grant names another pane.
    func reopenLast() {
        let panes = lastPanes
        guard !panes.isEmpty else { return }
        var errors: [String] = []
        var restored: [SavedPane] = []
        let wasKeeping = keepingList
        keepingList = true
        for pane in panes {
            if let trouble = addPane(kind: pane.kind, host: pane.host, name: pane.name, directory: pane.directory,
                                     unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session, reopened: true, claiming: pane.name, issue: pane.issue) {
                errors.append("\(pane.name): \(trouble)")
            } else {
                restored.append(pane)
            }
        }
        for pane in restored {
            if pane.coordinator, let trouble = bus.setCoordinator(pane.name) {
                errors.append("\(pane.name): \(trouble)")
            }
            for target in pane.mayRead {
                if let trouble = changeRead(pane.name, of: target, allowed: true) {
                    errors.append("\(pane.name): \(trouble)")
                }
            }
        }
        errors += resolvePendingReads()
        keepingList = wasKeeping
        let message = errors.joined(separator: " ")
        if !message.isEmpty || problem == reopenProblem { problem = message }
        reopenProblem = message
        // Preserve saved panes on disk when every pane failed to open.
        if !items.isEmpty { savePanes() }
    }

    /// Only an explicit dismissal discards saved panes that have not opened.
    func dismissLastPanes() {
        lastPanes = []
        pendingReads.removeAll()
        if problem == reopenProblem { problem = "" }
        reopenProblem = ""
        savePanes()
    }

    // MARK: roles (D21.2)

    private func mapPendingReadTargets(_ transform: (String) -> String?) {
        lastPanes = lastPanes.map { pane in
            SavedPane(kind: pane.kind, host: pane.host, directory: pane.directory, name: pane.name,
                      unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session, coordinator: pane.coordinator,
                      mayRead: pane.mayRead.compactMap(transform), issue: pane.issue)
        }
    }

    private func discardPendingReads(for name: String) {
        pendingReads.removeValue(forKey: name)
        mapPendingReadTargets { $0 == name ? nil : $0 }
    }

    private func changeRead(_ name: String, of target: String, allowed: Bool) -> String? {
        if bus.info(name) != nil, bus.info(target) == nil, lastPanes.contains(where: { $0.name == target }) {
            if allowed { pendingReads[name, default: []].insert(target) }
            else { pendingReads[name]?.remove(target) }
            return nil
        }
        let trouble = bus.setRead(name, of: target, allowed: allowed)
        if trouble == nil { pendingReads[name]?.remove(target) }
        return trouble
    }

    private func resolvePendingReads() -> [String] {
        var errors: [String] = []
        for name in pendingReads.keys.sorted() {
            for target in (pendingReads[name] ?? []).sorted() where bus.info(target) != nil {
                if let trouble = changeRead(name, of: target, allowed: true) { errors.append("\(name): \(trouble)") }
            }
        }
        return errors
    }

    /// Marks `name` as the coordinator, or none with nil; a menu choice of the owner's.
    func markCoordinator(_ name: String?) {
        if let trouble = bus.setCoordinator(name) { problem = trouble }
        savePanes()
    }

    /// Lets the worker `name` read `target`, or no longer; a menu choice of the owner's.
    func setRead(_ name: String, of target: String, allowed: Bool) {
        if let trouble = changeRead(name, of: target, allowed: allowed) { problem = trouble }
        savePanes()
    }

    /// A remote pane whose connection dropped can come back, if it has a session to come back to.
    func canReopen(_ item: Item) -> Bool {
        guard let info = bus.info(item.name) else { return false }
        return info.state == .exited && !info.host.isEmpty && bus.sessionId(item.name) != nil
    }

    func reopen(_ item: Item) {
        guard canReopen(item), let session = bus.sessionId(item.name) else { return }
        let host = bus.info(item.name)?.host ?? ""
        // its roles come back with it: its own mark and grants, and the grants others had on it
        let wasCoordinator = bus.coordinatorName == item.name
        let reads = bus.info(item.name)?.reads ?? []
        let readBy = bus.all.filter { $0.reads.contains(item.name) }.map(\.name)
        let wasKeeping = keepingList
        keepingList = true
        close(item.name, preservingPendingReads: true)
        if let trouble = addPane(kind: item.kind, host: host, name: item.name, directory: item.directory, unrestricted: item.unrestricted, unattended: item.unattended,
                                 session: session, reopened: true, issue: item.issue) {
            discardPendingReads(for: item.name)
            keepingList = wasKeeping
            problem = "\(item.name): \(trouble)"
            savePanes()
            return
        }
        var errors: [String] = []
        if wasCoordinator, let trouble = bus.setCoordinator(item.name) { errors.append(trouble) }
        for target in reads {
            if let trouble = bus.setRead(item.name, of: target, allowed: true) { errors.append(trouble) }
        }
        for worker in readBy {
            if let trouble = bus.setRead(worker, of: item.name, allowed: true) { errors.append(trouble) }
        }
        keepingList = wasKeeping
        if !errors.isEmpty { problem = errors.joined(separator: " ") }
        savePanes()
    }

    // MARK: bus server

    /// Listens on the bus port. A copy that was just quit may still hold the port for a moment (make run
    /// right after a quit), so a refused port is tried again for five seconds before it is a problem.
    private func startServer(attempt: Int = 0) {
        do {
            let bus = self.bus
            let server = try BusServer(port: UInt16(port)) { path, token, body in
                bus.handle(path: path, token: token, body: body)
            }
            bus.relayConfig = state.relayFile
            server.deferred = { path, token, body, reply in bus.relay(path: path, token: token, body: body, reply: reply) }
            self.server = server
            let port = self.port
            server.start { [weak self] error in
                guard let self, let error else { return }
                self.server = nil
                if attempt < 10 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.startServer(attempt: attempt + 1) }
                } else {
                    self.problem = "The bus could not listen on 127.0.0.1:\(port) (\(error)). Is another copy running?"
                }
            }
        } catch {
            problem = "The bus could not start on 127.0.0.1:\(port): \(error)"
        }
    }

    // MARK: smoke test

    /// DOJO_SMOKE=1: open one pane running `echo ok` (locally, or on DOJO_SMOKE_HOST over ssh), check its screen
    /// and the bus, then quit.
    /// Whether `view` has landed in a window at least `minAttachCount` times, is visible, and has non-trivial
    /// bounds enclosing the smoke click point `(20, 20)`.
    static func isClickReady(_ view: TerminalPane, minAttachCount: Int = 1) -> Bool {
        view.window != nil
            && view.windowAttachCount >= minAttachCount
            && !view.isHiddenOrHasHiddenAncestor
            && view.bounds.width > 20
            && view.bounds.height > 20
    }

    /// Clears `firstResponder` and clicks `(20, 20)` inside `view`, returning whether `view` became first responder.
    static func clickToFocus(_ view: TerminalPane) -> Bool {
        // Focus comes from the click, not from the model, as in the window.
        let windowNumber = view.window?.windowNumber ?? 0
        view.window?.makeFirstResponder(nil)
        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                                         timestamp: 0, windowNumber: windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: 1) {
            view.mouseDown(with: down)
        }
        if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                                       timestamp: 0, windowNumber: windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 0) {
            view.mouseUp(with: up)
        }
        return view.window?.firstResponder === view
    }

    private static func waitUntil(deadline: Date, condition: @MainActor () -> Bool) async -> Bool {
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// Drives the smoke swap -> tab -> click -> type sequence by waiting for actual window attachment and layout
    /// conditions instead of blind fixed delays.
    @discardableResult
    func runSmokeSwapTabClick(name: String, partner: String, typed: String, deadline: Date,
                              onFailure: (String) -> Void) async -> Bool {
        guard let item1 = items.first(where: { $0.name == name }),
              let item2 = items.first(where: { $0.name == partner }) else {
            onFailure("missing smoke panes \(name)/\(partner)")
            return false
        }
        let view1 = item1.view
        let view2 = item2.view

        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: 1) && Self.isClickReady(view2, minAttachCount: 1)
        }) else {
            onFailure("panes did not land in a window before swap (window \(view1.window != nil), attaches \(view1.windowAttachCount))")
            return false
        }

        swap(name, with: partner)
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(20))
        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: 1)
        }) else {
            onFailure("pane left the window after swap")
            return false
        }

        let nextAttach = view1.windowAttachCount + 1
        show(tab: item1.id)
        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: nextAttach)
        }) else {
            onFailure("pane did not land in tab before click (window \(view1.window != nil), attaches \(view1.windowAttachCount)/\(nextAttach))")
            return false
        }

        guard Self.clickToFocus(view1) else {
            onFailure("a click did not focus the pane")
            return false
        }
        checkPanePointer(view1)
        guard !typed.isEmpty else { return true }
        for character in typed + "\r" {
            let c = String(character)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: view1.window?.windowNumber ?? 0, context: nil,
                                            characters: c, charactersIgnoringModifiers: c, isARepeat: false,
                                            keyCode: character == "\r" ? 36 : 0) {
                view1.keyDown(with: event)
            }
        }
        return true
    }

    func runSmoke() {
        let name = "shell-1"
        let host = ProcessInfo.processInfo.environment["DOJO_SMOKE_HOST"] ?? ""
        if let problem = addPane(kind: .shell, host: host, name: name) {
            print("DOJO_SMOKE failed: \(problem)")
            exit(1)
        }
        let deadline = Date().addingTimeInterval(15)
        // A local pane gets a line typed in through the view, as keys, once re-parenting has settled.
        let typed = host.isEmpty ? "typed" : ""
        let expected = host.isEmpty ? "ok typed" : "ok"
        if host.isEmpty {
            // A second pane, swapped with the first as a drag would do it, then the first shown in its own tab:
            // re-parented twice, it must still take keys.
            addPane(kind: .shell, host: "", name: "shell-2")
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runSmokeSwapTabClick(name: name, partner: "shell-2", typed: typed, deadline: deadline) { reason in
                    print("DOJO_SMOKE failed: \(reason)")
                    exit(1)
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.failIfSeen()
                let screen = self.items.first(where: { $0.name == name })?.view.screenText() ?? ""
                if self.bus.info(name)?.state == .exited, screen.contains(expected), self.problem.isEmpty {
                    timer.invalidate()
                    Task { await self.finishSmoke(name) }
                } else if Date() > deadline {
                    timer.invalidate()
                    print("DOJO_SMOKE failed: state \(self.bus.info(name)?.state.rawValue ?? "none"), screen \(screen.debugDescription), problem \(self.problem.debugDescription)")
                    exit(1)
                }
            }
        }
    }

    /// A smoke that reached the owner's screen or keyboard ends there, saying what did.
    private func failIfSeen() {
        let problems = Headless.problems
        guard !problems.isEmpty else { return }
        for problem in problems { print("DOJO_SMOKE failed: \(problem)") }
        closeAll()
        exit(1)
    }

    /// What a pane is given, and what a login shell finds, as a pane runs it: the throwaway home, and no way to
    /// the owner's. A login shell reads the owner's profile, so it is the one to ask, not this process.
    private func proveContained() async {
        let home = state.root.deletingLastPathComponent().path
        let real = Headless.realHome
        let pane = Launcher.paneEnvironment(from: ProcessInfo.processInfo.environment, adding: [:])
        let shell = #"printf '<%s>' "$HOME""#
        let script = #"test -e "$HOME/.dojo/runner-start.sh" && echo script-found"#
        let contained = await Launcher.helpLists("<\(home)>", command: shell, loginShell: loginShell)
        let owners = await Launcher.helpLists("<\(real)>", command: shell, loginShell: loginShell)
        let script0 = await Launcher.helpLists("script-found", command: script, loginShell: loginShell)
        guard pane["HOME"] == home, contained, !owners, !script0 else {
            print("DOJO_SMOKE failed: a pane's home is \(pane["HOME"] ?? "unset"), in a login shell contained \(contained), the owner's \(owners), Runner's script found \(script0)")
            exit(1)
        }
    }

    /// The cue on the pane header follows the keys: after a click, to a tab, to the overview, and to the pane
    /// that takes the place of one closed.
    private func proveFocus(_ name: String) async {
        func expect(_ pane: String, after step: String) async {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let id = items.first(where: { $0.name == pane })?.id, focusedPane == id else {
                let actual = items.first { $0.id == focusedPane }?.name ?? "no pane"
                print("DOJO_SMOKE failed: after \(step) the cue is on \(actual), not \(pane)")
                exit(1)
            }
            expectLit(pane, after: step)
        }
        await expect(name, after: "a click")
        // Dimming follows a click, a digit on the Tabs menu, and stays put while the keys are in no pane.
        if let other = items.first(where: { $0.name != name }) {
            show(tab: nil)
            await expect(name, after: "the overview")
            click(other.view)
            await expect(other.name, after: "a click on the other pane")
            other.view.window?.makeFirstResponder(nil)
            try? await Task.sleep(nanoseconds: 300_000_000)
            expectLit(other.name, after: "the keys leaving every pane")
            var last = other.name
            for (i, agent) in agents.prefix(8).enumerated() {
                press(digit: i + 2)
                await expect(agent.name, after: "Cmd-\(i + 2)")
                last = agent.name
            }
            press(digit: 1)
            await expect(last, after: "Cmd-1")
            click(items.first { $0.name == name }!.view)
            await expect(name, after: "a click back")
        }
        addPane(kind: .shell, host: "", name: "shell-3")
        show(tab: items.last?.id)
        await expect("shell-3", after: "showing a tab")
        show(tab: nil)
        await expect("shell-3", after: "showing the overview")
        close("shell-3")
        await expect(name, after: "closing the pane with the keys")
    }

    /// D80: Cmd-Return through the menu bar reaches the pane with the keys.
    private func proveSendNow(_ name: String) {
        sentNow = nil
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: mainWindow?.windowNumber ?? 0,
                                           context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
              NSApp.mainMenu?.performKeyEquivalent(with: event) == true, sentNow == name else {
            print("DOJO_SMOKE failed: Cmd-Return went to \(sentNow ?? "no pane"), not \(name)")
            exit(1)
        }
    }

    /// D81: the menu bar has Cmd-V as Paste for whatever holds the keys, and that is the pane, which pastes from
    /// a clipboard of the smoke's own. A smoke is never in front, so AppKit has no key window to send the menu's
    /// action to: it goes to the window's first responder here.
    private func provePaste(_ name: String) async {
        guard let view = items.first(where: { $0.name == name })?.view else { return }
        var paste: NSMenuItem?
        for menu in NSApp.mainMenu?.items ?? [] {
            for item in menu.submenu?.items ?? [] where item.keyEquivalent == "v" && item.keyEquivalentModifierMask == .command {
                paste = item
            }
        }
        guard let paste, let action = paste.action, paste.target == nil, view.window?.firstResponder === view,
              view.validateUserInterfaceItem(paste) else {
            print("DOJO_SMOKE failed: Cmd-V is not Paste for the pane with the keys (\(paste?.title ?? "no such key"))")
            exit(1)
        }
        let board = NSPasteboard(name: NSPasteboard.Name("dojo-smoke-\(getpid())"))
        board.clearContents()
        board.setString("pasted", forType: .string)
        var sent: [UInt8] = []
        view.clipboard = board
        view.onSend = { sent += $0 }
        NSApp.sendAction(action, to: view.window?.firstResponder, from: paste)
        try? await Task.sleep(nanoseconds: 300_000_000)
        view.onSend = nil
        view.clipboard = .general
        board.releaseGlobally()
        guard String(decoding: sent, as: UTF8.self).contains("pasted") else {
            print("DOJO_SMOKE failed: Cmd-V sent \(String(decoding: sent, as: UTF8.self).debugDescription), not the clipboard's text")
            exit(1)
        }
    }

    private func expectLit(_ pane: String, after step: String) {
        let lit = items.filter { !$0.view.dimmed }.map(\.name)
        guard lit == [pane] else {
            print("DOJO_SMOKE failed: after \(step) the lit panes are \(lit), not \(pane)")
            exit(1)
        }
    }

    private func click(_ view: TerminalPane) {
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                      windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                    windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        if let down, let up {
            view.mouseDown(with: down)
            view.mouseUp(with: up)
        }
    }

    /// Cmd and a digit, through the menu bar as a key press goes.
    private func press(digit: Int) {
        let key = String(digit)
        // SwiftUI fills a menu's ForEach when the menu is about to show, and an app that is never in front
        // does not get that far by itself.
        if let tabs = NSApp.mainMenu?.items.first(where: { $0.title == "Tabs" })?.submenu { tabs.delegate?.menuNeedsUpdate?(tabs) }
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: mainWindow?.windowNumber ?? 0,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0),
              NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            print("DOJO_SMOKE failed: Cmd-\(digit) did nothing")
            exit(1)
        }
    }

    /// Sends a pane the hook events a harness would.
    private func smokeHooks(_ pane: String, _ events: [[String: Any]]) {
        for event in events {
            _ = bus.handle(path: "/hook", token: tokens[pane], body: (try? JSONSerialization.data(withJSONObject: event)) ?? Data())
        }
    }

    /// The whole path from a hook to what the owner sees, on the second pane: a prompt behind another tab,
    /// reported twice as Claude Code does, then answered, then a finished turn.
    private func proveAttention(_ name: String) async {
        guard let first = items.first(where: { $0.name == name }), let second = items.first(where: { $0.name != name }) else { return }
        // D23: macOS shows the Dock badge only for an app that asked for badges. The smoke cannot see the
        // Dock, so it checks the ask.
        guard Notifier.options.contains(.alert), Notifier.options.contains(.badge) else {
            print("DOJO_SMOKE failed: the app asks for \(Notifier.options), not alerts and badges")
            exit(1)
        }
        func expect(_ step: String, waiting wanted: Int, unseen seen: Bool, notified: [String]) async {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let badge = NSApp.dockTile.badgeLabel
            guard waiting == wanted, unseen.contains(second.id) == seen, smokeNotified == notified, (badge != nil) == !unseen.isEmpty else {
                print("DOJO_SMOKE failed: after \(step): waiting \(waiting), unseen \(unseen.count), badge \(badge ?? "none"), notified \(smokeNotified)")
                exit(1)
            }
        }
        let prompt = "\(second.name) prompt", finished = "\(second.name) finished"
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        smokeHooks(second.name, [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "PermissionRequest"],
                                 ["hook_event_name": "Notification", "notification_type": "permission_prompt"]])
        await expect("a prompt behind a tab", waiting: 1, unseen: true, notified: [prompt])
        show(tab: second.id)
        await expect("viewing it", waiting: 1, unseen: false, notified: [prompt])
        smokeHooks(second.name, [["hook_event_name": "PostToolUse"]])
        await expect("answering it", waiting: 0, unseen: false, notified: [prompt])
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        smokeHooks(second.name, [["hook_event_name": "Stop"], ["hook_event_name": "Stop"]])
        await expect("a finish behind a tab", waiting: 0, unseen: true, notified: [prompt, finished])
        show(tab: nil)
        await expect("the overview, which is not viewing it", waiting: 0, unseen: true, notified: [prompt, finished])
        show(tab: second.id)
        await expect("opening its tab", waiting: 0, unseen: false, notified: [prompt, finished])
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        show(tab: nil)
    }

    private func finishSmoke(_ name: String) async {
        if bus.info(name)?.host.isEmpty == true {
            await proveContained()
            await proveFocus(name)
            proveSendNow(name)
            await provePaste(name)
            await proveAttention(name)
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/panes")!)
        request.httpMethod = "POST"
        request.setValue(tokens[name], forHTTPHeaderField: "X-Dojo-Token")
        request.timeoutInterval = 5
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["you"] as? String == name else {
            print("DOJO_SMOKE failed: the bus did not answer on 127.0.0.1:\(port)")
            exit(1)
        }
        await proveLive(name)
        await proveOutside()
        let host = bus.info(name)?.host ?? ""
        let location = host.isEmpty ? "locally" : "on \(host) (\(remoteShells[name] == .windows ? "Windows" : "POSIX") shell)"
        let dims = items.first(where: { $0.name == name })?.view.terminalDimensions
        let font = items.first(where: { $0.name == name })?.view.font
        failIfSeen()
        let tab = shown.pane == nil ? "the overview" : "its own tab"
        print("DOJO_SMOKE ok: pane \(name) echoed the typed line \(location) in \(tab), the bus answered on 127.0.0.1:\(port), terminal \(dims?.cols ?? 0)x\(dims?.rows ?? 0), font \(font?.fontName ?? "none") \(font?.pointSize ?? 0)")
        // DOJO_SMOKE_SHOT=<file.png>: a picture of the overview with both panes, for a look at the chrome.
        if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT"], !shot.isEmpty {
            let window = items.first(where: { $0.name == name })?.view.window
            items.first { $0.name != name }?.view.show(Array(AppModel.sample.utf8))
            // One pane in each state a smoke does not reach by itself. No hook reports starting.
            for pane in ["shell-3", "shell-4", "shell-5"] { addPane(kind: .shell, host: "", name: pane) }
            show(tab: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.bus.setState("shell-5", .starting)
                self.smokeHooks("shell-3", [["hook_event_name": "UserPromptSubmit"]])
                self.smokeHooks("shell-4", [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "PermissionRequest"]])
                self.smokeHooks("shell-2", [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "Stop"]])
                // DOJO_SMOKE_SHOT_LABELS=1: D15's labels and idle flag in the picture.
                if ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_LABELS"] == "1" { self.smokeLabels() }
                self.failIfSeen()
                self.write(shot: shot, of: window)
                // DOJO_SMOKE_SHOT_PICKER=<file.png>: the picker as well, drawn in the window.
                guard let picker = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_PICKER"], !picker.isEmpty else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Task { await self.endSmoke() } }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.picking = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        self.failIfSeen()
                        self.write(shot: picker, of: window)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Task { await self.endSmoke() } }
                    }
                }
            }
            return
        }
        await endSmoke()
    }

    /// D15: a label set over the bus reaches the bus and the throwaway live.json within its second, and
    /// clears again, so the pictures after it look as before.
    private func proveLive(_ name: String) async {
        func label(_ text: String) async -> Bool {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/label")!)
            request.httpMethod = "POST"
            request.setValue(tokens[name], forHTTPHeaderField: "X-Dojo-Token")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text])
            request.timeoutInterval = 5
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
            return (response as? HTTPURLResponse)?.statusCode == 200 && bus.info(name)?.label == text
        }
        guard await label("SMOKE1") else {
            print("DOJO_SMOKE failed: the bus did not take the pane's label")
            exit(1)
        }
        try? await Task.sleep(nanoseconds: UInt64((LiveState.interval + 0.5) * 1_000_000_000))
        let listed = LiveState.read(state.liveFile)?.first { $0["name"] as? String == name }
        guard listed?["label"] as? String == "SMOKE1", listed?["state"] as? String == bus.info(name)?.state.rawValue else {
            print("DOJO_SMOKE failed: live.json has \(String(describing: listed)), not the pane with its label")
            exit(1)
        }
        _ = await label("")
    }

    /// The pictures' labels: one pane flagged idle with a claim, one at work with one, as if twelve minutes had gone.
    private func smokeLabels() {
        for (pane, text) in [("shell-2", "B11, D15"), ("shell-3", "R6.45.1"), ("shell-5", "a label of forty characters, the longest")] {
            _ = bus.handle(path: "/label", token: tokens[pane], body: (try? JSONSerialization.data(withJSONObject: ["text": text])) ?? Data())
        }
        bus.now = { Date().addingTimeInterval(12 * 60) }
        bus.tick()
    }

    /// D15 (b): off with no switch; on with the owner's switch, over HTTP with the token file's token; off
    /// again when it goes, token file and all. It sends only to a pane that does not exist: nothing is typed.
    private func proveOutside() async {
        func status(_ token: String?) async -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/outside/send")!)
            request.httpMethod = "POST"
            if let token { request.setValue(token, forHTTPHeaderField: "X-Dojo-Outside-Token") }
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["pane": "no-such-pane", "text": "smoke"])
            request.timeoutInterval = 5
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { return 0 }
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        func fail(_ why: String) -> Never {
            print("DOJO_SMOKE failed: the outside route \(why)")
            exit(1)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: state.outsideTokenFile.path) || bus.outsideToken != nil { fail("is on with no switch") }
        if await status("anything") != 401 { fail("answers with no switch") }
        fm.createFile(atPath: state.outsideSwitch.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        refreshOutside()
        guard let data = fm.contents(atPath: state.outsideTokenFile.path),
              let token = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["token"] as? String else {
            fail("wrote no token file with the switch there")
        }
        if await status(token) != 404 { fail("did not reach the bus with the token file's token") }
        if await status("wrong") != 401 { fail("took a wrong token") }
        try? fm.removeItem(at: state.outsideSwitch)
        refreshOutside()
        if fm.fileExists(atPath: state.outsideTokenFile.path) { fail("left its token file after the switch went") }
        if await status(token) != 401 { fail("still answers after the switch went") }
    }

    /// Quits as the app quits, then proves the next launch's offer: the panes outlive the quit, with their
    /// session, and the button brings them back. DOJO_SMOKE_SHOT_EMPTY=<file.png>: the empty window with it.
    private func endSmoke() async {
        let window = items.first?.view.window
        let names = items.map(\.name)
        let local = items.allSatisfy { bus.info($0.name)?.host.isEmpty == true }
        picking = false
        // A made-up id, on a pane that has had a turn.
        if local, let pane = names.first {
            smokeHooks(pane, [["hook_event_name": "UserPromptSubmit", "session_id": "11111111-2222-3333-4444-555555555555"]])
        }
        closeAll()
        // D15: a Dojo that quit leaves no live.json for a reader to take for running.
        if FileManager.default.fileExists(atPath: state.liveFile.path) {
            print("DOJO_SMOKE failed: live.json is still there after quitting")
            exit(1)
        }
        if local {
            lastPanes = SavedPanes.load(state.panesFile)
            guard lastPanes.map(\.name) == names, lastPanes.contains(where: { $0.session != nil }) else {
                print("DOJO_SMOKE failed: after quitting, the list holds \(lastPanes.map(\.name)), not \(names), or no session")
                exit(1)
            }
            if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_EMPTY"], !shot.isEmpty {
                try? await Task.sleep(nanoseconds: 500_000_000)
                failIfSeen()
                write(shot: shot, of: window)
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            reopenLast()
            guard items.map(\.name) == names, lastPanes.isEmpty, problem.isEmpty else {
                print("DOJO_SMOKE failed: reopening gave \(items.map(\.name)), not \(names); \(problem)")
                exit(1)
            }
            closeAll()
            await smokeFreshHeader(in: window)
        }
        try? FileManager.default.removeItem(at: state.root)
        exit(0)
    }

    /// Two reopened agent panes, one with a session to resume: only the other says it started fresh.
    /// DOJO_SMOKE_SHOT_REOPENED=<file.png>: then reopen one pane with another failing, for the saved-pane controls.
    private func smokeFreshHeader(in window: NSWindow?) async {
        addPane(kind: .claude, host: "", name: "resumed", session: "11111111-2222-3333-4444-555555555555", reopened: true)
        addPane(kind: .claude, host: "", name: "fresh", reopened: true)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let marked = items.filter(\.startedFresh).map(\.name)
        guard items.count == 2, marked == ["fresh"] else {
            print("DOJO_SMOKE failed: of \(items.map(\.name)) the header says started fresh on \(marked), not on fresh alone")
            exit(1)
        }
        if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_REOPENED"], !shot.isEmpty {
            closeAll()
            let missing = state.root.appendingPathComponent("unavailable-folder").path
            lastPanes = SavedPanes.load(state.panesFile).map { pane in
                SavedPane(kind: pane.kind, host: pane.host,
                          directory: pane.name == "fresh" ? missing : pane.directory,
                          name: pane.name, unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session,
                          coordinator: pane.coordinator, mayRead: pane.mayRead)
            }
            reopenLast()
            guard items.map(\.name) == ["resumed"], lastPanes.map(\.name) == ["fresh"] else {
                print("DOJO_SMOKE failed: partial reopen did not retain the unopened pane")
                exit(1)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            failIfSeen()
            write(shot: shot, of: window)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        closeAll()
    }

    /// The sixteen terminal colours, one to a line, and a relayed message, for the smoke's picture.
    private static let sample = "[from: shell-1] a relayed message\r\n" + ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"].enumerated().map { i, colour in
        "\u{1b}[\(30 + i)m\(colour) MMMM\u{1b}[0m  \u{1b}[\(90 + i)mbright \(colour) MMMM\u{1b}[0m\r\n"
    }.joined() + "regular MMMM  \u{1b}[1mbold MMMM\u{1b}[0m  \u{1b}[3mitalic MMMM\u{1b}[0m  \u{1b}[2mdim MMMM\u{1b}[0m\r\n"

    /// Writes a window to a PNG, for the smoke's pictures: the window server's own image of it, title bar
    /// included, because the panes draw on the GPU and a view's cached drawing leaves them blank. An app
    /// needs no permission for its own windows. The window stays parked, and is only made opaque for this.
    /// D19: over a pane the pointer is Dojo's white I-beam, asked for the way AppKit asks (through the runtime).
    /// DOJO_SMOKE_POINTER=<file.png>: its picture at 2x, for a render of a pane with the pointer over it.
    private func checkPanePointer(_ view: NSView) {
        NSCursor.arrow.set()
        let moved = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                       windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        view.perform(#selector(NSView.cursorUpdate(with:)), with: moved)
        guard NSCursor.current === PanePointer.cursor, PanePointer.cursor !== NSCursor.iBeam else {
            print("DOJO_SMOKE failed: the pointer over a pane is not Dojo's I-beam")
            exit(1)
        }
        guard let file = ProcessInfo.processInfo.environment["DOJO_SMOKE_POINTER"], !file.isEmpty else { return }
        let cursor = PanePointer.cursor
        guard let rep = cursor.image.representations.compactMap({ $0 as? NSBitmapImageRep })
                .first(where: { $0.pixelsWide == Int(cursor.image.size.width) * 2 }),
              let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: file))) != nil else {
            print("DOJO_SMOKE pointer failed: no 2x picture for \(file)")
            exit(1)
        }
        print("DOJO_SMOKE pointer: \(file) \(rep.pixelsWide)x\(rep.pixelsHigh), hot spot \(cursor.hotSpot.x),\(cursor.hotSpot.y)")
    }

    private func write(shot: String, of window: NSWindow?) {
        guard let window else {
            print("DOJO_SMOKE shot failed: no window for \(shot)")
            exit(1)
        }
        window.alphaValue = 1
        for item in items { item.view.drawMetalFrameNow() }
        CATransaction.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  (try? png.write(to: URL(fileURLWithPath: shot))) != nil else {
                print("DOJO_SMOKE shot failed: the window server gave no picture for \(shot)")
                exit(1)
            }
            print("DOJO_SMOKE shot: \(shot) \(image.width)x\(image.height)")
        }
    }

    /// The picker opened a pane of `kind` with the tick as given: the next one starts the same way.
    func rememberTick(_ kind: HarnessKind, _ ticked: Bool, unattended: Bool) {
        unrestrictedKinds = Permissions.remember(kind, ticked: ticked, unattended: unattended, in: state.unrestrictedFile)
    }

    /// A folder picker for the New terminal sheet; nil when cancelled.
    static func chooseFolder() -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Use folder"
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    private static func userShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/zsh"
    }
}
