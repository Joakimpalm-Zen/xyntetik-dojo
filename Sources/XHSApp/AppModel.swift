import AppKit
import BockaUI
import SwiftTerm
import XHSCore

/// The window's state: the panes, the bus and its HTTP server.
@MainActor
final class AppModel: NSObject, ObservableObject {
    enum ServicePolicy {
        /// Normal app or `DOJO_SMOKE=1` process: manages tools (when non-smoke), HTTP server, and 1s timer.
        case app
        /// Isolated unit-test instance: never touches `~/.dojo`, never installs tools, never binds a listener.
        case test
        /// D40, `make stage` (DOJO_STAGE=1): a visible copy for the README's pictures, beside an open Dojo. The
        /// bus server, the timer and notifications run as in the app, on a state root and a port of its own.
        /// Nothing of the owner's moves: no tool copy into ~/.dojo, no "dojo install" (so no Codex entries and
        /// no agy plugin). Its panes run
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

    typealias Item = DesktopPane<TerminalPane>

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
    /// The card at the top of the Runner tab, as the core made it.
    @Published private(set) var runnerLocal: RunnerLocalView?
    @Published private(set) var runnerStatusLine: RunnerStatusLine?
    @Published private(set) var runnerBadge: RunnerStatusLine.Badge?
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
    /// Every pane's text size, changed by Cmd-plus, Cmd-minus and Cmd-0.
    @Published private(set) var fontSize: CGFloat = TerminalPane.defaultFont.pointSize
    /// Hosts used for remote panes, latest first (~/.dojo/hosts).
    @Published private(set) var recentHosts: [String] = []
    /// Start folders used before, latest first (~/.dojo/folders).
    @Published private(set) var recentFolders: [String] = []
    /// The harnesses the owner last opened with "Skip permission prompts" ticked (~/.dojo/unrestricted):
    /// the picker starts each that way. None on a fresh install (D21.1).
    @Published private(set) var unrestrictedKinds: Set<HarnessKind> = []

    /// Panes with a prompt or a finished turn the owner has not viewed. The Dock badge counts them.
    @Published private(set) var unseen: Set<ObjectIdentifier> = [] {
        didSet { NSApp.dockTile.badgeLabel = unseen.isEmpty ? nil : String(unseen.count) }
    }
    /// What a smoke would have notified, in place of notifying.
    private(set) var smokeNotified: [String] = []
    private lazy var notifier: Notifier = {
        let notifier = Notifier(record: state.notificationsFile)
        notifier.onOpen = { [weak self] pane in self?.open(pane) }
        return notifier
    }()
    func suggestedName(for kind: HarnessKind) -> String { roster.suggestedName(for: kind) }

    var lastPanes: [SavedPane] { roster.waiting }
    private var reopenProblem = ""
    /// The pane that has the keys, nil when none has.
    @Published private(set) var focusedPane: ObjectIdentifier?
    private var focusWatch: NSKeyValueObservation?
    private(set) weak var mainWindow: NSWindow?
    private var restoreWatch: NSObjectProtocol?
    private var statusWindowWatches: [NSObjectProtocol] = []
    /// The pane that should hold the keys. A move between the grid and a tab drops them, at a moment SwiftUI
    /// picks, so this pane takes them back when it lands.
    private weak var keyPane: TerminalPane? { didSet { dimPanes(); syncRunnerStatusScope() } }

    let bus = Bus()
    private lazy var desktop = DesktopSession<TerminalPane>(
        bus: bus, roles: runnerRoles, useRoles: policy == .app, state: state, port: port, loginShell: loginShell,
        items: { [weak self] in self?.items ?? [] }, willChange: { [weak self] in self?.objectWillChange.send() })
    var roster: PaneRoster { desktop.roster }
    private var launcher: PaneLauncher { desktop.launcher }
    var outside: OutsideRoute { desktop.outside }
    let port: Int
    let smoke: Bool
    @Published private(set) var appearance: DojoAppearance = .system

    func selectAppearance(_ choice: DojoAppearance) {
        do {
            try choice.save(to: state)
            appearance = choice
            applyAppearance()
        } catch {
            problem = "Could not save the theme. " + error.localizedDescription
        }
    }

    func applyAppearance() {
        switch appearance {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    let state: StatePaths
    private let policy: ServicePolicy
    let loginShell: String
    private(set) var tokens: [String: String] = [:]
    private(set) var remoteShells: [String: RemoteShell] = [:]
    private lazy var powerHold: PowerHold? = (smoke || policy == .test) ? nil : PowerHold()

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
        loginShell = AppModel.userShell()
        // Making it asks nothing: see `show`.
        runnerTab = RunnerTab(beside: program, roles: policy == .app && !smoke ? runnerRoles : nil)
        super.init()
        if let plan { BockaHost.connect(plan, liveFile: state.liveFile, transport: smoke ? nil : PlanTransport(bus)) }
        appearance = DojoAppearance.load(from: state)
        runnerTab?.onChange = { [weak self] in
            guard let self, let tab = self.runnerTab else { return }
            self.runnerRows = tab.rows
            // What is typed in a form is kept until the rows themselves change.
            if self.runnerGroups != tab.groups {
                self.runnerValues = [:]
                self.runnerGroups = tab.groups
            }
            self.runnerLooking = tab.looking
            self.runnerLocal = tab.localView
        }
        // The card changes with each reading: it alone is published then.
        runnerTab?.onLocalChange = { [weak self] in
            guard let self, let card = self.runnerTab?.localView, card != self.runnerLocal else { return }
            self.runnerLocal = card
        }
        runnerLocal = runnerTab?.localView
        if let wanted, wanted != port { problem = "DOJO_PORT is \(wanted); a port is 1 to 65535. Using \(port)." }
        // The tools (and the move from ~/.xhs) come first, so the recent lists are read from the right folder.
        if policy == .app, !smoke, let trouble = tools.copy() {
            problem = trouble
        }
        recentHosts = RecentHosts.load(state.hostsFile)
        recentFolders = RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder)
        unrestrictedKinds = Permissions.remembered(state.unrestrictedFile)
        if policy == .app, !smoke {
            runnerRoles.onStatusLine = { [weak self] line in
                guard let self else { return }
                self.runnerStatusLine = line
                if self.runnerBadge != self.runnerRoles.statusBadge {
                    self.runnerBadge = self.runnerRoles.statusBadge
                }
                self.runnerStatusBusy = self.runnerRoles.statusActionBusy
            }
        }
        bus.openItem = { [weak self] issue in
            guard let plan = self?.plan else { return nil }
            return BockaHost.linkedItem(plan, store: issue.store, id: issue.id)
        }
        desktop.bind(reopen: { [weak self] binding, next in self?.moveSession(binding, to: next) ?? false },
                     clearAttention: { [weak self] in self?.clearAttention($0) },
                     changed: { [weak self] in
            guard let self else { return }
            self.revision &+= 1
            self.syncPowerHold()
            self.syncRunnerStatusScope()
        }, save: { [weak self] in self?.savePanes() }, attention: { [weak self] name, attention in self?.attend(name, attention) })
        guard policy != .test else { return }
        desktop.start(problem: { [weak self] in self?.problem = $0 },
                      refresh: { [weak self] in self?.refreshOutside() })
        // "dojo install" once the bus is up, off the main thread (D39)
        if policy == .app, !smoke {
            bus.followClaims()
            tools.install { [weak self] trouble in
                Task { @MainActor in
                    if let trouble { self?.problem = trouble }
                }
            }
        }
    }

    /// Stops timers/listeners, closes every pane, and removes `live.json` when a test finishes.
    func stopForTesting() {
        clearStatusWindowWatches()
        for name in items.map(\.name) { close(name) }
        desktop.stop()
    }


    var agents: [Item] { items }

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

    /// SwiftTerm owns the scrollback, selection and next/previous controls.
    func findInPane() {
        guard !picking, let pane = items.first(where: { $0.id == focusedPane }), shown.shows(pane.id) else { return }
        let item = NSMenuItem()
        item.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        pane.view.performFindPanelAction(item)
    }

    /// D80: Cmd-Return, for the pane with the keys. Never from behind the picker.
    func sendNow() {
        guard !picking, let pane = items.first(where: { ObjectIdentifier($0.view) == focusedPane }) else { return }
        sentNow = pane.name
        bus.sendNow(pane.name)
    }

    /// The pane the last Cmd-Return was for; the smoke reads it.
    var sentNow: String?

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
        if smoke || policy == .test { smokeNotified.append("\(name) \(attention.rawValue)") } else { notifier.post(id: item.runnerPaneID, pane: name, attention) }
    }

    /// The pane with the keys is viewed, once the owner is in front.
    func markSeen() {
        guard ownerInFront, let focusedPane, unseen.contains(focusedPane) else { return }
        if let item = items.first(where: { $0.id == focusedPane }) { clearAttention(item) }
    }

    private func clearAttention(_ item: Item) {
        guard unseen.contains(item.id) else { return }
        unseen.remove(item.id)
        if !smoke, policy != .test { notifier.withdraw(item.runnerPaneID) }
    }

    /// Starts listening for clicks on notifications, also those from before a relaunch, and records what
    /// macOS allows the app (D23).
    func startNotifying() {
        guard policy != .test else { return }
        _ = notifier
    }

    /// A click on a notification: the app in front, on that pane's tab.
    private func open(_ id: String) {
        guard let item = agents.first(where: { $0.runnerPaneID == id }) else { return }
        NSApp.activate(ignoringOtherApps: true)
        show(tab: item.id)
    }

    /// The next tab (Cmd-Shift-]) or the previous (Cmd-Shift-[), through the overview.
    func stepTab(_ step: Int) {
        show(TabOrder.step(step > 0 ? 1 : -1, from: shown, in: tabStrip))
    }

    /// The (+) sheet's line for Pi and Deshi: which Runner the pane will use.
    func pickerRunnerLine(kind: HarnessKind, host rawHost: String) -> String {
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        return LocalRunner.pickerLine(kind: kind, host: host, controller: runnerTab != nil)
    }

    // MARK: panes

    /// Also checked when the folder chooser returns, in case another pane opened meanwhile.
    private func showExistingWorker(_ link: IssueLink) -> Bool {
        switch link.worker(open: items.map({ ($0.name, $0.issue) }), saved: lastPanes) {
        case .new: return false
        case .focus(let name):
            problem = ""
            if let item = items.first(where: { $0.name == name }) { show(.pane(item.id)) }
        case .saved(let name):
            problem = "The saved pane \(name) is linked to \(link.id). Choose Reopen to continue it."
        }
        return true
    }

    func startWorker() {
        guard let plan, let item = BockaHost.selectedItem(plan) else {
            problem = "Select a Bocka item first."
            return
        }
        let link = IssueLink(id: item.id, store: item.store)
        guard !showExistingWorker(link) else { return }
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
        guard !showExistingWorker(link) else { return }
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
        let opening: PaneRoster.Opening
        do {
            opening = try roster.opening(kind, host: rawHost, name: rawName, directory: rawDirectory, claiming: saved, issue: issue)
        } catch { return error.reason }
        let (host, name, directory, linked) = (opening.host, opening.name, opening.directory, opening.issue)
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
        let token = bus.add(name: name, kind: kind, host: host, unrestricted: unrestricted, assignment: linked?.assignment, io: view)
        tokens[name] = token
        if !host.isEmpty { recentHosts = RecentHosts.remember(host, in: state.hostsFile) }
        if !directory.isEmpty { recentFolders = RecentHosts.remember(directory, in: state.foldersFile, valid: RecentHosts.isFolder) }
        items.append(Item(name: name, kind: kind, unrestricted: unrestricted, unattended: unattended, view: view, issue: linked, directory: directory))
        syncPowerHold()
        if let session { bus.setSession(name, session) }
        savePanes()
        Task { await launch(view, token: token, reopened: reopened) }
        let id = ObjectIdentifier(view)
        if !shown.shows(id) { show(tab: id) } else { give(keys: view) }
        return nil
    }

    private func moveSession(_ binding: RunnerRoles.Binding, to target: RunnerRoles.Target) -> Bool {
        guard tokens[binding.name] != nil else { return false }
        return desktop.move(binding, to: target) { [weak self] index, terminal, token, plan in
            guard let self else { return }
            self.tokens[self.items[index].name] = token
            self.items[index].runnerTarget = target
            self.syncRunnerStatusScope()
            self.start(terminal, plan)
        }
    }

    private func launch(_ terminal: TerminalPane, token: String, reopened: Bool) async {
        guard let item = items.first(where: { $0.view === terminal }) else { return }
        let preview = smoke && HarnessKind.pickable.contains(item.kind)
        let plan = await launcher.prepare(terminal, pane: roster.saved(item), token: token, reopened: reopened,
                                          previewOnly: preview, dark: terminal.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua) { update in
            guard let index = items.firstIndex(where: { $0.view === terminal }) else { return }
            switch update {
            case .session: savePanes()
            case .startedFresh:
                items[index].startedFresh = true
            case .target(let target):
                items[index].runnerTarget = target
                syncRunnerStatusScope()
            case .remoteShell(let shell): remoteShells[terminal.paneName] = shell
            case .note(let text): terminal.feed(text: text)
            }
        }
        if let plan { start(terminal, plan) }
    }

    private func start(_ view: TerminalPane, _ plan: LaunchPlan) {
        let env = bus.launchEnvironment(plan, from: ProcessInfo.processInfo.environment) { [weak view] in
            view?.processID ?? 0
        }
        view.startProcess(executable: plan.executable, args: plan.args,
                          environment: env.map { "\($0.key)=\($0.value)" }.sorted(),
                          execName: nil, currentDirectory: plan.directory ?? NSHomeDirectory())
    }

    /// Renames a pane. Returns a message for the header when the name is not usable.
    func rename(_ name: String, to rawNew: String) -> String? {
        let new = rawNew.trimmingCharacters(in: .whitespaces).lowercased()
        guard let index = items.firstIndex(where: { $0.name == name }) else { return "no pane named '\(name)'" }
        if let problem = roster.nameProblem(new, excluding: name) { return problem }
        if let problem = bus.rename(name, to: new) { return problem }
        tokens[new] = tokens.removeValue(forKey: name)
        remoteShells[new] = remoteShells.removeValue(forKey: name)
        items[index].name = new
        items[index].view.paneName = new
        roster.renamed(name, to: new)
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
        savePanes()
        if let focused { give(keys: focused) }
    }

    func close(_ name: String, preservingPendingReads: Bool = false) {
        guard let item = items.first(where: { $0.name == name }) else { return }
        if !preservingPendingReads { roster.closed(name) }
        // Re-parenting the grid drops the first responder; give it back to the pane that had it.
        var focused = items.first { $0.view !== item.view && $0.view.window?.firstResponder === $0.view }?.view
        let hadKeys = item.view.window?.firstResponder === item.view
        let place = agents.firstIndex { $0.id == item.id }
        item.view.onExit = nil
        item.view.terminate()
        bus.remove(name)
        clearAttention(item)
        launcher.closed(item.view)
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
        roster.preservingList { for item in items { close(item.name) } }
        desktop.stop()
        powerHold?.release()
    }

    private func syncPowerHold() {
        powerHold?.update(states: items.map { bus.info($0.name)?.state ?? .starting })
    }

    /// The owner switched the outside route on or off: the token file and the bus follow within seconds.
    func refreshOutside() {
        let next = desktop.refreshOutside(problem: problem)
        if next != problem { problem = next }
    }

    // MARK: reopening

    private func savePanes() {
        desktop.save()
    }

    private func restore(_ pane: SavedPane, claiming: String? = nil) -> String? {
        addPane(kind: pane.kind, host: pane.host, name: pane.name, directory: pane.directory,
                unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session,
                reopened: true, claiming: claiming, issue: pane.issue)
    }

    func reopenLast() {
        guard !lastPanes.isEmpty else { return }
        let message = roster.reopen { restore($0, claiming: $0.name) }
        if !message.isEmpty || problem == reopenProblem { problem = message }
        reopenProblem = message
        // Preserve saved panes on disk when every pane failed to open.
        if !items.isEmpty { savePanes() }
    }

    /// Only an explicit dismissal discards saved panes that have not opened.
    func dismissLastPanes() {
        roster.dismiss()
        if problem == reopenProblem { problem = "" }
        reopenProblem = ""
        savePanes()
    }

    // MARK: roles (D21.2)

    /// Marks `name` as the coordinator, or none with nil; a menu choice of the owner's.
    func markCoordinator(_ name: String?) {
        if let trouble = roster.markCoordinator(name) { problem = trouble }
        savePanes()
    }

    /// Lets the worker `name` read `target`, or no longer; a menu choice of the owner's.
    func setRead(_ name: String, of target: String, allowed: Bool) {
        if let trouble = roster.setRead(name, of: target, allowed: allowed) { problem = trouble }
        savePanes()
    }

    /// A remote pane whose connection dropped can come back, if it has a session to come back to.
    func canReopen(_ item: Item) -> Bool {
        roster.canReconnect(item.name)
    }

    func reopen(_ item: Item) {
        guard canReopen(item) else { return }
        if let trouble = desktop.reconnect(item, shown: shown, replace: { pane in
            close(pane.name, preservingPendingReads: true)
            return restore(pane)
        }, swap: swap, show: show) { problem = trouble }
        savePanes()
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
