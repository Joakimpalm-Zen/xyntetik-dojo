import BockaGTK
import CDojoUI
import Foundation
import XHSCore

/// The Linux window's state: the panes, the bus and its HTTP server. The Mac's is `AppModel`; what the two
/// share is in XHSCore, and what is here follows `AppModel` step for step where the platform allows.
///
/// What the Mac has that this does not is listed in docs/guide.md, under Ubuntu.
@MainActor
final class LinuxModel {
    struct StatePaths {
        let root: URL
        var runnerHome: URL { root.appendingPathComponent("runner") }
        var hostsFile: URL { root.appendingPathComponent("hosts") }
        var foldersFile: URL { root.appendingPathComponent("folders") }
        var panesFile: URL { root.appendingPathComponent("panes.json") }
        var unrestrictedFile: URL { root.appendingPathComponent("unrestricted") }
        var relayFile: URL { root.appendingPathComponent("relay") }
        var auditFolder: URL { root.appendingPathComponent("audit") }
        /// The window's size, for the next start: width, height and whether it was maximized.
        var windowFile: URL { root.appendingPathComponent("window") }
        var liveFile: URL { root.appendingPathComponent("live.json") }
        var outsideSwitch: URL { root.appendingPathComponent("outside") }
        var outsideTokenFile: URL { root.appendingPathComponent("outside-token") }
    }

    struct Item {
        var name: String
        let kind: HarnessKind
        let unrestricted: Bool
        let unattended: Bool
        let pane: LinuxPane
        let runnerPaneID = UUID().uuidString.lowercased()
        var runnerTarget: RunnerRoles.Target? = nil
        var issue: IssueLink? = nil
        /// The start folder as given, empty for the home folder.
        let directory: String
        /// Reopened with no session to resume. The header says so.
        var startedFresh = false
        /// A Runner strip: the state its log last opened or closed for.
        var logFor: PaneState?
    }

    let bus = Bus()
    let port: Int
    /// A launch proof with no person at the screen (DOJO_SMOKE=1): a state folder of its own, no tools
    /// copied, one shell pane, and the app quits by itself.
    let smoke: Bool
    /// A smoke that a check drives with real clicks and keys (DOJO_SMOKE_DRIVEN=1, with DOJO_SMOKE=1):
    /// the same state folder of its own and no tools copied, but no routine of its own. It opens one
    /// shell pane and stays up; its sessions count as running, so that closing asks as it does for a
    /// person; and it writes what it shows to the file DOJO_TEST_STATE names.
    let driven: Bool
    private let drivenState: String?
    private var drivenWritten = Data()
    private var drivenTimer: DispatchSourceTimer?
    let state: StatePaths
    private let loginShell: String
    private(set) var items: [Item] = []
    private var app: OpaquePointer?
    /// The Runner tab, for the control program beside this program. Nil: there is none, and the
    /// window has no such tab.
    private let runnerRoles = RunnerRoles()
    private var runnerTab: RunnerTab?
    /// D77: the screen's state, which says whether the window paints.
    private var screenPower = ScreenPower()
    private var windowVisible = false
    private var displayedStatusLine: RunnerStatusLine?
    private var displayedStatusBusy = false
    private var server: BusServer?
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private var tokens: [String: String] = [:]
    private var remoteShells: [String: RemoteShell] = [:]
    /// Each remote pane's end of its own forward to the bus.
    private var remotePorts: [ObjectIdentifier: Int] = [:]
    /// D12: the port here where a remote Runner pane's forward brings its host's Runner.
    private var runnerForwards: [ObjectIdentifier: Int] = [:]
    private var piFlagCheck: Task<Bool, Never>?
    /// Saved panes not opened yet, offered until they reopen or the owner dismisses them.
    private var lastPanes: [SavedPane] = []
    private var reopenProblem = ""
    /// Saved read grants whose owner is open but whose target is still waiting to reopen.
    private var pendingReads: [String: Set<String>] = [:]
    /// Set while quitting: the panes close, and the list of them must outlive that.
    private var keepingList = false
    /// The text size every pane starts with: 10.5 points, as on the Mac.
    static let defaultTextSize = 10.5
    /// Every pane's text size, changed by the text size keys.
    private var fontSize = LinuxModel.defaultTextSize
    private let live: LiveState
    private lazy var outside = OutsideRoute(switchFile: state.outsideSwitch, tokenFile: state.outsideTokenFile, port: port)
    private var problem = "" { didSet { showProblem() } }
    /// What Runner serves on this machine, empty when it does not answer; asked when the picker opens.
    private var runnerModel = ""
    /// Who answers on Runner's port: Runner, or another server of the owner's (llama-server, for one), which
    /// the pi panes use as it is and a Runner pane steps aside for. Empty when nothing answers.
    private var servedBy = ""
    /// Another server than Runner holds Runner's port.
    private var foreignServer: Bool { !runnerModel.isEmpty && servedBy != "Runner" }
    /// The models the last Runner pane found to fit this machine (~/.dojo/runner/fits), largest first.
    private var runnerFits: [RunnerFit] = []
    /// Optional local GGUF override (~/.dojo/runner/local or ~/.dojo/runner/local.saved).
    private var runnerLocal: RunnerLocalOverride?
    /// The model the owner chose for Runner panes (~/.dojo/runner/model), empty for the largest that fits.
    private var runnerChoice = ""
    /// Optional context override (~/.dojo/runner/context), empty for Auto.
    private var runnerContext = ""
    /// Panes with a prompt or a finished turn the owner has not viewed. Their tabs are marked.
    private var unseen: Set<ObjectIdentifier> = []
    /// Panes with a desktop notification out, by name. Viewing, renaming or closing the pane takes it back:
    /// the dock counts the notifications still on the desktop.
    private var notified: Set<String> = []

    init() {
        let env = ProcessInfo.processInfo.environment
        smoke = env["DOJO_SMOKE"] == "1"
        driven = smoke && env["DOJO_SMOKE_DRIVEN"] == "1"
        drivenState = driven ? env["DOJO_TEST_STATE"].flatMap { $0.isEmpty ? nil : $0 } : nil
        let home = FileManager.default.homeDirectoryForCurrentUser
        let root = smoke
            ? FileManager.default.temporaryDirectory.appendingPathComponent("dojo-smoke-\(UUID().uuidString)")
            : home.appendingPathComponent(".dojo")
        state = StatePaths(root: root)
        let wanted = env["DOJO_PORT"].flatMap { Int($0) }
        port = wanted.flatMap { (1...65535).contains($0) ? $0 : nil } ?? Launcher.defaultPort
        live = LiveState(url: state.liveFile)
        loginShell = LinuxModel.userShell()
        if let wanted, wanted != port { problem = "DOJO_PORT is \(wanted); a port is 1 to 65535. Using \(port)." }
    }

    /// Runs the window until it closes. Returns the exit status.
    func run() -> Int32 {
        var callbacks = DojoAppCallbacks()
        callbacks.ctx = Unmanaged.passUnretained(self).toOpaque()
        callbacks.activate = { ctx, app in
            guard let ctx, let app else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).activated(app) }
        }
        callbacks.add = { ctx, kind, host, folder, name, unrestricted, unattended in
            guard let ctx, let kind, let harness = HarnessKind(rawValue: String(cString: kind)) else { return nil }
            let host = host.map { String(cString: $0) } ?? "", folder = folder.map { String(cString: $0) } ?? ""
            let name = name.map { String(cString: $0) } ?? ""
            let trouble = MainActor.assumeIsolated {
                LinuxModel.from(ctx).picked(kind: harness, host: host, name: name, directory: folder, unrestricted: unrestricted != 0, unattended: unattended != 0)
            }
            return trouble.flatMap { strdup($0) }
        }
        callbacks.saved = { ctx, reopen in
            guard let ctx else { return }
            MainActor.assumeIsolated { reopen != 0 ? LinuxModel.from(ctx).reopenLast() : LinuxModel.from(ctx).dismissLastPanes() }
        }
        callbacks.plan_shown = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).plan?.takeFocus() }
        }
        callbacks.runner_hidden = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).runnerTab?.stopMonitoring() }
        }
        callbacks.runner_asked = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).runnerTab?.look() }
        }
        callbacks.runner_manage = { ctx, group, action in
            guard let ctx else { return }
            MainActor.assumeIsolated {
                let model = LinuxModel.from(ctx)
                guard let tab = model.runnerTab, let app = model.app else { return }
                var values: [String: String] = [:]
                if tab.groups.indices.contains(Int(group)), let form = tab.groups[Int(group)].form {
                    for field in form.visibleFields {
                        guard let text = dojo_app_runner_value(app, field.key) else { return }
                        values[field.key] = String(cString: text)
                    }
                }
                tab.manage(group: Int(group), action: Int(action), values: values)
            }
        }
        callbacks.runner_status_open = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).openRunnerFromStatusLine() }
        }
        callbacks.runner_status_action = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).triggerRunnerStatusAction() }
        }
        callbacks.shown_changed = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).syncRunnerStatusScope() }
        }
        callbacks.window_visible = { ctx, visible in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).windowVisibilityChanged(visible != 0) }
        }
        callbacks.may_close = { ctx in
            guard let ctx else { return 1 }
            return MainActor.assumeIsolated {
                let model = LinuxModel.from(ctx)
                // An edit in the plan that is not saved: the window stays, shows the plan, and says why.
                if let app = model.app, model.plan?.unsavedEdits != nil {
                    dojo_app_show_plan(app)
                    model.problem = LinuxModel.unsavedPlanEdit
                    return 0
                }
                return 1
            }
        }
        callbacks.closing = { ctx in
            guard let ctx else { return 1 }
            MainActor.assumeIsolated {
                // A look that is under way is given up, which ends the program it asked.
                LinuxModel.from(ctx).runnerTab?.giveUp()
                LinuxModel.from(ctx).closeAll()
            }
            return 1
        }
        callbacks.zoom = { ctx, step in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).zoom(step == 0 ? nil : Double(step)) }
        }
        callbacks.live = { ctx in
            guard let ctx else { return 0 }
            return MainActor.assumeIsolated { Int32(LinuxModel.from(ctx).livePanes) }
        }
        callbacks.active = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).markSeen() }
        }
        callbacks.open_pane = { ctx, name in
            guard let ctx, let name else { return }
            let pane = String(cString: name)
            MainActor.assumeIsolated { LinuxModel.from(ctx).open(pane) }
        }
        callbacks.picker = { ctx, kind, host, opening, info in
            guard let ctx, let info, let kind, let harness = HarnessKind(rawValue: String(cString: kind)) else { return }
            let host = host.map { String(cString: $0) } ?? ""
            MainActor.assumeIsolated { LinuxModel.from(ctx).fill(&info.pointee, kind: harness, host: host, opening: opening != 0) }
        }
        callbacks.screen = { ctx, mode, shielded in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).screenChanged(powerSaveMode: mode, shielded: shielded != 0) }
        }
        callbacks.choose_model = { ctx, spelling in
            guard let ctx, let spelling else { return }
            let model = String(cString: spelling)
            MainActor.assumeIsolated { LinuxModel.from(ctx).chooseRunnerModel(model) }
        }
        callbacks.choose_context = { ctx, value in
            guard let ctx, let value else { return }
            let context = String(cString: value)
            MainActor.assumeIsolated { LinuxModel.from(ctx).chooseRunnerContext(context) }
        }
        // A launch proof runs beside a Dojo that is open; the app itself is one a machine.
        // The window opens at the size it had: three numbers in ~/.dojo/window, as the Mac keeps its frame.
        let saved = ((try? String(contentsOf: state.windowFile, encoding: .utf8)) ?? "").split(separator: " ").compactMap { Int32($0) }
        let size = saved.count == 3 && saved[0] >= 640 && saved[1] >= 400 && !smoke ? saved : [0, 0, 0]
        return dojo_app_run("com.xyntetik.dojo", smoke ? 0 : 1, size[0], size[1], size[2], callbacks)
    }

    private nonisolated static func from(_ ctx: UnsafeMutableRawPointer) -> LinuxModel {
        Unmanaged<LinuxModel>.fromOpaque(ctx).takeUnretainedValue()
    }

    /// The plan's part of the window, made by Bocka's package: nil in a smoke, unless it names a plan.
    private var plan: BockaPlanPart?
    /// What the window says when it stays open for an edit in the plan. It is taken away again once the
    /// edit is saved or cancelled: the line has no button of its own, and it is no longer true.
    private static let unsavedPlanEdit = "An edit in the plan is not saved. Save it or cancel it, then close the window."

    private func startWorker() {
        guard let plan, let item = plan.selectedItem() else {
            problem = "Select a Bocka item first."
            return
        }
        let recent = RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder)
        let path = IssueLink.suggest(repos: item.repos, recent: recent)
        plan.chooseCheckout(title: "Choose the checkout for \(item.id)", initial: path) { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.plan?.selectedItem() == item else { self.problem = "The selected plan item changed."; return }
                let link = IssueLink(id: item.id, store: item.store)
                if let error = self.addPane(kind: .deshi, host: "", name: "", directory: path, issue: link) {
                    self.problem = error
                } else {
                    self.problem = ""
                    self.items.last?.pane.showAlone()
                }
            }
        }
    }

    private func revealIssue(_ link: IssueLink) {
        guard let app else { return }
        dojo_app_show_plan(app)
        if plan?.reveal(id: link.id, store: link.store) == true { problem = "" }
        else { problem = "Open the original Bocka plan for \(link.id). The item is unavailable here." }
    }

    /// Puts the plan on its tab. The plan is the one `bocka use` chose, as in Bocka's own window. A
    /// smoke shows none, since the plan a person chose is theirs and not a test's, unless
    /// DOJO_SMOKE_PLAN names a folder to show.
    private func addPlan(_ app: OpaquePointer) {
        let named = ProcessInfo.processInfo.environment["DOJO_SMOKE_PLAN"].flatMap { $0.isEmpty ? nil : $0 }
        guard !smoke || named != nil, let window = dojo_app_window(app) else { return }
        let plan = BockaPlanPart(window: window, plan: smoke ? named : nil)
        self.plan = plan
        // The widgets are Bocka's, made through its own way to GTK: they cross as pointers without a type.
        plan.addWorkerButton { [weak self] in
            MainActor.assumeIsolated { self?.startWorker() }
        }
        dojo_app_set_plan(app, plan.bar, plan.content)
    }

    /// The Runner tab, for the control program beside this program. Where there is none the window
    /// has no such tab, and nothing here runs. Nothing is asked now either: the look waits for the tab to be
    /// opened or its Refresh to be pressed (`RunnerTab`), and this only draws the rows it has.
    private func addRunnerTab(_ app: OpaquePointer) {
        guard let tab = RunnerTab(beside: RunnerControl.ownProgram(), roles: smoke && !driven ? nil : runnerRoles) else { return }
        runnerTab = tab
        // GTK can map the window before the activation callback creates the tab.
        syncRunnerStatusVisibility()
        tab.onChange = { [weak self, weak tab] in
            guard let app = self?.app, let tab else { return }
            dojo_app_runner_clear(app)
            if tab.canManage && !tab.looking {
                dojo_app_runner_action(app, tab.groups.isEmpty ? "Manage" : "Update controls", -1, -1)
            }
            for (index, group) in tab.groups.enumerated() {
                if let fields = group.comparison {
                    dojo_app_runner_comparison(app, group.title, fields.requested, fields.loaded, fields.heading ? 1 : 0)
                } else {
                    dojo_app_runner_line(app, group.title, 0)
                }
                if let meter = group.meter { dojo_app_runner_meter(app, meter.runner, meter.other) }
                for field in group.form?.visibleFields ?? [] {
                    dojo_app_runner_field(app, field.key, field.label, field.value, field.file ? 1 : 0, field.disabledReason == nil ? 1 : 0)
                    if let reason = field.disabledReason { dojo_app_runner_line(app, reason, 0) }
                }
                for (key, action) in group.actions.enumerated() {
                    dojo_app_runner_action(app, action.title, Int32(index), Int32(key))
                }
            }
            for row in tab.rows { dojo_app_runner_line(app, row.text, row.warns ? 1 : 0) }
        }
        dojo_app_set_runner(app)
    }

    /// The window is up: the tools, the lists, the bus and its server, as `AppModel.init` on the Mac.
    private func activated(_ app: OpaquePointer) {
        self.app = app
        addPlan(app)
        addRunnerTab(app)
        showProblem()
        // The tools come first, so the recent lists are read from the right folder.
        if !smoke, let trouble = ToolInstall.copy() { problem = trouble }
        lastPanes = SavedPanes.load(state.panesFile)
        // D21.2: one line per bus operation, in the app's own folder (a smoke's is an isolated one).
        bus.record = BusRecord(directory: state.auditFolder)
        runnerRoles.sessionForReview = { [weak self] binding in self?.bus.sessionId(binding.name) }
        runnerRoles.reopen = { [weak self] binding, next in self?.moveSession(binding, to: next) ?? false }
        runnerRoles.protectDelivery(on: bus)
        if !(smoke && !driven) {
            runnerRoles.onStatusLine = { [weak self] _ in self?.renderRunnerStatus() }
        }
        bus.onRunnerTurn = { [weak self] name, data in self?.runnerRoles.report(data, from: name) }
        bus.onChange = { [weak self] in
            guard let self else { return }
            self.refreshHeaders()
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
        startServer()
        // "dojo install" once the bus is up, off the main thread (D39)
        if !smoke {
            bus.followClaims()
            ToolInstall.install { [weak self] trouble in
                MainActor.assumeIsolated {
                    if let trouble { self?.problem = trouble }
                }
            }
        }
        refreshOutside()
        showSaved()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.bus.tick()
                self.ticks += 1
                if self.problem == LinuxModel.unsavedPlanEdit, self.plan?.unsavedEdits == nil { self.problem = "" }
                if self.ticks % 5 == 0 {
                    self.fillRunnerHeader()
                    self.refreshOutside()
                }
            }
        }
        timer.resume()
        self.timer = timer
        if driven { runDriven() } else if smoke { runSmoke() }
    }

    /// One shell pane, and the window's state written ten times a second for the check that drives it.
    private func runDriven() {
        if let trouble = addPane(kind: .shell, host: "", name: "driven") {
            print("DOJO_SMOKE failed: \(trouble)")
            exit(1)
        }
        guard drivenState != nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.writeDrivenState() } }
        timer.resume()
        drivenTimer = timer
    }

    private func writeDrivenState() {
        guard let app, let drivenState else { return }
        var places: [String: [Double]] = [:]
        for what in ["planTab", "runnerTab", "runnerRefresh", "runnerManage", "runnerChoice", "runnerSwitch", "runnerReview", "runnerSwitchConfirm", "runnerVersions", "runnerInstall", "runnerHub", "runnerModel", "runnerHeaders", "runnerDownload", "runnerLive", "runnerHistory", "runnerSettings", "runnerDetails", "runnerEdit", "runnerContext", "runnerMore", "runnerBack", "runnerOptions", "runnerCPU", "runnerSave", "runnerStatus", "runnerStatusAction", "allTab", "pane", "paneClose", "close", "issue"] {
            var x = 0.0, y = 0.0
            if dojo_app_test_place(app, what, &x, &y) != 0 { places[what] = [x.rounded(), y.rounded()] }
        }
        let statusLineObject: Any
        if let line = runnerRoles.statusLine {
            statusLineObject = [
                "scope": line.scope,
                "condition": line.condition,
                "memory": line.memory.figure,
                "hasMeter": line.memory.meter != nil,
                "decode": line.decode.rate,
                "sparklineCount": line.decode.samples.count,
                "loadSplits": line.decode.samples.filter(\.newLoad).count,
                "reuse": line.reuse.text,
                "slots": line.slots.text,
                "action": line.action?.title ?? "",
                "step": Int(dojo_app_runner_status_step(app)),
            ]
        } else {
            statusLineObject = NSNull()
        }
        let state: [String: Any] = [
            "shown": dojo_app_shows_plan(app) != 0 ? "plan" : dojo_app_shows_runner(app) != 0 ? "runner" : "panes",
            "runnerRows": runnerTab?.rows.map(\.text) ?? [],
            "runnerGroups": runnerTab?.groups.map(\.title) ?? [],
            "runnerLooking": runnerTab?.looking ?? false,
            "runnerStatusLine": statusLineObject,
            "panes": items.count,
            "live": livePanes,
            "problem": problem,
            "windows": Int(dojo_app_test_windows()),
            "unsavedInThePlan": plan?.unsavedEdits ?? "",
            "paneText": String((items.first?.pane.screenText() ?? "").suffix(400)),
            "where": places,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != drivenWritten else { return }
        drivenWritten = data
        try? data.write(to: URL(fileURLWithPath: drivenState), options: .atomic)
    }

    private func showProblem() {
        if let app { dojo_app_set_problem(app, problem) }
    }

    // MARK: headers

    /// Text as Pango markup takes it.
    private static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func toned(_ text: String, _ colour: String) -> String {
        "<span foreground=\"\(colour)\">\(escaped(text))</span>"
    }

    /// The Mac's tones that read as text: coral ink for what the owner should notice, teal ink for the coordinator.
    private static let coralInk = "#8C3A21", tealInk = "#0B5E54"

    static func permissionBadge(_ kind: HarnessKind, unrestricted: Bool, unattended: Bool) -> String? {
        if unattended { return toned("unattended", coralInk) }
        return Permissions.unrestricted(kind, ticked: unrestricted) ? toned("unrestricted", coralInk) : nil
    }

    /// The words after the name, as the Mac's header has them: what the pane is and where, its role, whether
    /// it acts without asking, its folder and its model. Its label is a capsule of its own (`showLabel`).
    private func words(_ item: Item, _ info: Bus.Info?) -> String {
        var parts: [String] = []
        parts.append(LinuxModel.escaped(item.kind.title))
        parts.append(LinuxModel.escaped(info?.host.isEmpty == false ? info!.host : "local"))
        if info?.role == "coordinator" {
            parts.append(LinuxModel.toned("coordinator", LinuxModel.tealInk))
        } else if let reads = info?.reads, !reads.isEmpty {
            parts.append(LinuxModel.escaped(reads.count == 1 ? "reads \(reads[0])" : "reads \(reads.count) panes"))
        }
        if let badge = LinuxModel.permissionBadge(item.kind, unrestricted: item.unrestricted, unattended: item.unattended) {
            parts.append(badge)
        }
        if let warning = item.runnerTarget?.contextWarning(for: item.kind) {
            parts.append(LinuxModel.toned(warning, LinuxModel.coralInk))
        }
        if item.startedFresh { parts.append(LinuxModel.toned("started fresh", LinuxModel.coralInk)) }
        if !item.directory.isEmpty { parts.append(LinuxModel.escaped((item.directory as NSString).lastPathComponent)) }
        if let model = info?.model, !model.isEmpty { parts.append(LinuxModel.escaped(model)) }
        if let progress = info?.progress {
            parts.append(LinuxModel.toned(progress.summary(maxActive: 40), LinuxModel.tealInk))
        }
        return parts.joined(separator: "   ")
    }

    /// A long idle time as the label says it.
    private static func minutes(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    /// A label cut to the room it has, the tab's being shorter (`PaneLabel.shown` on the Mac).
    private static func shown(_ label: String, compact: Bool) -> String {
        let room = compact ? 16 : Bus.maxLabelLength
        return label.count > room ? String(label.prefix(room - 1)) + "\u{2026}" : label
    }

    /// D15: the pane's own label beside its name and on its tab. Idle with a label for long, it turns coral
    /// and says for how long, so a pane that stopped while holding work stands out.
    private func showLabel(_ item: Item, _ info: Bus.Info?) {
        guard let info, !info.label.isEmpty else { return item.pane.setLabel("", tab: "", idle: "", tip: "") }
        let idle = info.idleFlag.map { "idle \(LinuxModel.minutes($0))" } ?? ""
        let tip = info.idleFlag.map { "Idle for \(LinuxModel.minutes($0)) while labelled \(info.label): it may have stopped with work in hand" }
            ?? info.label
        item.pane.setLabel(LinuxModel.shown(info.label, compact: false), tab: LinuxModel.shown(info.label, compact: true),
                           idle: idle, tip: tip)
    }

    /// What the bus holds for the pane, before the state word.
    private func note(_ info: Bus.Info?) -> String {
        LinuxModel.escaped(info?.deliveryNote ?? "")
    }

    /// A Runner strip's phase word, as the Mac's: serving must read at a glance.
    private static func phase(_ state: PaneState?) -> String {
        switch state {
        case .running: return "SERVING"
        case .exited: return "STOPPED"
        default: return "LOADING"
        }
    }

    /// One phrase after the phase: what is being picked or fetched, what is served, or where to look.
    private static func status(_ info: Bus.Info?) -> String {
        guard let info else { return "" }
        switch info.state {
        case .running:
            let place = info.host.isEmpty ? "127.0.0.1:8080" : info.host
            return info.model.isEmpty ? "on \(place)" : "\(info.model) on \(place)"
        case .exited: return "open the log to see why"
        default: return info.model.isEmpty ? "picking a model that fits \(info.host.isEmpty ? "this machine" : info.host)"
                                           : info.model.replacingOccurrences(of: "fetching ", with: "fetching and loading ")
        }
    }

    private struct Budget: Equatable {
        var name: String
        var line: UsageLine
    }
    private var displayedBudgets: [Budget] = []

    private func refreshUsage() {
        guard let app else { return }
        let budgets = items.compactMap { item -> Budget? in
            let info = bus.info(item.name)
            guard info?.state != .exited, let line = UsageLine.of(item.kind, info?.usage) else { return nil }
            return Budget(name: item.name, line: line)
        }
        guard displayedBudgets != budgets else { return }
        displayedBudgets = budgets
        dojo_usage_clear(app)
        for budget in budgets {
            let line = budget.line
            dojo_usage_pane(app, budget.name, "\(budget.name), \(line.words)")
            if line.windows.isEmpty {
                dojo_usage_field(app, "", line.tone == .out ? "usage limit reached" : "usage unknown", -1, line.tone == .out ? 1 : 0)
            }
            for window in line.windows {
                dojo_usage_field(app, window.name, window.amount, window.left ?? -1, window.tone >= .low ? 1 : 0)
            }
            if let reset = line.reset { dojo_usage_field(app, "", "back \(reset)", -1, 1) }
        }
    }

    private func refreshHeaders() {
        refreshUsage()
        for index in items.indices {
            let item = items[index]
            let info = bus.info(item.name)
            let state = info?.state ?? .starting
            if item.kind == .runner {
                item.pane.setStrip(phase: LinuxModel.phase(info?.state), state: state, status: LinuxModel.status(info),
                                   canReopen: canReopen(item))
                // The log is open while Runner starts and closes once it serves; the owner's own click stands
                // until the state next changes.
                if item.logFor != state {
                    items[index].logFor = state
                    item.pane.setLogOpen(state != .running)
                }
            } else {
                item.pane.setHeader(name: item.name, words: words(item, info), note: note(info), state: state,
                                    stateWord: finishedUnseen(item) ? "finished" : state.rawValue,
                                    unseen: finishedUnseen(item))
                showLabel(item, info)
            }
        }
    }

    // MARK: what needs the owner

    /// The owner is at the window: it is the one in front. A smoke stands in for an owner who is.
    private var ownerInFront: Bool { smoke || app.map { dojo_app_is_active($0) != 0 } ?? false }

    /// The pane finished a turn the owner has not viewed.
    private func finishedUnseen(_ item: Item) -> Bool {
        unseen.contains(ObjectIdentifier(item.pane)) && bus.info(item.name)?.state == .idle
    }

    /// A pane stopped at a prompt or finished its turn. It is marked unless the owner is looking at it, and
    /// a notification goes out when the owner cannot see it: the window is away, or another pane's tab shows.
    private func attend(_ name: String, _ attention: Attention) {
        guard let item = items.first(where: { $0.name == name }) else { return }
        let id = ObjectIdentifier(item.pane)
        let keys = items.first { $0.pane.hasKeys }.map { ObjectIdentifier($0.pane) }
        if !Seen.viewed(active: ownerInFront, keys: keys, pane: id) {
            unseen.insert(id)
            refreshHeaders()
        }
        let shown = items.first { $0.pane.isAlone }.map { ObjectIdentifier($0.pane) }
        guard !smoke, Seen.notifies(active: ownerInFront, shown: shown, pane: id), let app else { return }
        dojo_app_notify(app, name, attention == .prompt ? "needs you" : "finished")
        notified.insert(name)
    }

    /// The pane's notification taken back, when one is out.
    private func withdraw(_ name: String) {
        guard notified.remove(name) != nil, let app else { return }
        dojo_app_withdraw(app, name)
    }

    /// The pane with the keys is viewed, once the owner is in front.
    private func markSeen() {
        guard ownerInFront, let item = items.first(where: { $0.pane.hasKeys }) else { return }
        withdraw(item.name)
        if unseen.remove(ObjectIdentifier(item.pane)) != nil { refreshHeaders() }
    }

    /// A click on a notification: that pane's tab.
    private func open(_ name: String) {
        items.first { $0.name == name }?.pane.showAlone()
    }

    private func windowVisibilityChanged(_ visible: Bool) {
        windowVisible = visible
        syncRunnerStatusVisibility()
    }

    private func syncRunnerStatusVisibility() {
        guard !(smoke && !driven), runnerTab != nil else { return }
        runnerRoles.setStatusLineVisible(windowVisible && screenPower.paints)
    }

    private func syncRunnerStatusScope() {
        guard !(smoke && !driven), let app else { return }
        let shown: Shown<ObjectIdentifier>
        if dojo_app_shows_plan(app) != 0 {
            shown = .bocka
        } else if dojo_app_shows_runner(app) != 0 {
            shown = .runner
        } else if let alone = items.first(where: { $0.kind != .runner && $0.pane.isAlone }) {
            shown = .pane(ObjectIdentifier(alone.pane))
        } else {
            shown = .all
        }
        let agentItems = items.filter { $0.kind != .runner }
        let focused = agentItems.first(where: { $0.pane.isFocused }).map { ObjectIdentifier($0.pane) }
        let panes = agentItems.map { item -> (id: ObjectIdentifier, live: Bool, target: RunnerRoles.Target?) in
            (ObjectIdentifier(item.pane), bus.info(item.name)?.state != .exited, item.runnerTarget)
        }
        runnerRoles.setStatusFocus(RunnerStatusLine.focusTarget(shown: shown, focusedPane: focused, panes: panes))
    }

    private func renderRunnerStatus() {
        guard let app else { return }
        let line = runnerRoles.statusLine
        let busy = runnerRoles.statusActionBusy
        guard displayedStatusLine != line || displayedStatusBusy != busy else { return }
        displayedStatusLine = line
        displayedStatusBusy = busy
        guard let line else {
            dojo_runner_status_clear(app)
            return
        }
        let sparkValues = line.decode.samples.map { $0.normalized ?? -1 }
        let sparkLoads = line.decode.samples.map { Int32($0.newLoad ? 1 : 0) }
        sparkValues.withUnsafeBufferPointer { values in
            sparkLoads.withUnsafeBufferPointer { loads in
                dojo_runner_status_trend(app, values.baseAddress, loads.baseAddress, Int32(sparkValues.count))
            }
        }
        dojo_runner_status_set(
            app,
            line.scope,
            line.condition,
            Int32(line.tone.rawValue),
            line.conditionDetail,
            line.memory.label,
            line.memory.meter?.runner ?? -1,
            line.memory.meter?.other ?? 0,
            line.memory.figure,
            line.memory.detail,
            line.memory.stale ? 1 : 0,
            line.decode.rate,
            line.decode.detail,
            line.decode.stale ? 1 : 0,
            line.reuse.text,
            line.reuse.detail,
            line.reuse.stale ? 1 : 0,
            line.slots.text,
            line.slots.detail,
            line.slots.stale ? 1 : 0,
            line.action?.title ?? "",
            line.action?.detail ?? "",
            busy ? 1 : 0,
            line.summary
        )
    }

    private func openRunnerFromStatusLine() {
        guard let app, runnerTab != nil else { return }
        if dojo_app_shows_runner(app) == 0 { dojo_app_show_runner(app) }
    }

    private func triggerRunnerStatusAction() {
        guard let action = runnerRoles.statusLine?.action, !runnerRoles.statusActionBusy else { return }
        Task { [weak self] in
            if let trouble = await self?.runnerRoles.perform(action), !trouble.isEmpty {
                self?.problem = trouble
            }
        }
    }

    // MARK: Runner

    /// The Runner pane starting or serving on `host` ("" for this machine). One a machine (D12).
    private func runnerPane(host: String) -> Bus.Info? {
        bus.all.last { $0.kind == .runner && $0.host == host && $0.state != .exited }
    }

    /// Where this machine reaches a Runner pane's server: its own 8080, or a remote pane's forward (D12).
    private func runnerURL(of pane: Bus.Info) -> String? {
        guard !pane.host.isEmpty else { return Launcher.runnerURL }
        guard let item = items.first(where: { $0.name == pane.name }), let port = runnerForwards[ObjectIdentifier(item.pane)] else { return nil }
        return Launcher.runnerURL(forward: port)
    }

    /// A Runner pane shows the model it serves once its server answers, each at its own URL.
    private func fillRunnerHeader() {
        let waiting = bus.all.filter { $0.kind == .runner && $0.state == .running && ($0.model.isEmpty || $0.model.hasPrefix("fetching ")) }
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

    /// The Runner a pi pane here uses: this machine's own when it answers, else a remote Runner pane that
    /// serves, through its forward (D12). nil: no Runner answers.
    private func runnerForLocalPi() async -> (url: String, model: String)? {
        if let model = await Launcher.fetchRunnerModel() { return (Launcher.runnerURL, model) }
        for pane in bus.all.reversed() where pane.kind == .runner && !pane.host.isEmpty && pane.state == .running {
            guard let url = runnerURL(of: pane), let model = await Launcher.fetchRunnerModel(at: url) else { continue }
            return (url, model)
        }
        return nil
    }

    // MARK: panes

    private func takenPaneNames(excludingLive: Set<String> = [], claiming saved: String? = nil) -> Set<String> {
        var pending = lastPanes
        if let saved, let index = pending.firstIndex(where: { $0.name == saved }) { pending.remove(at: index) }
        return Set(bus.names.filter { !excludingLive.contains($0) } + pending.map(\.name))
    }

    private func paneNameProblem(_ name: String, excludingLive: Set<String> = [], claiming saved: String? = nil) -> String? {
        guard PaneNames.isValid(name) else { return PaneNames.rule }
        guard takenPaneNames(excludingLive: excludingLive, claiming: saved).contains(name) else { return nil }
        return bus.names.contains(name) && !excludingLive.contains(name) ? "\(name) is already open."
            : "Reopen or dismiss the saved pane named \(name) first."
    }

    /// The picker's Open, and its Start/Restart Runner. The tick is remembered for the agent, as on the Mac (D21.1).
    private func picked(kind: HarnessKind, host: String, name: String, directory: String, unrestricted: Bool, unattended: Bool) -> String? {
        let ticked = Permissions.canAsk(kind) && unrestricted && !unattended
        if kind == .runner, host.trimmingCharacters(in: .whitespaces).isEmpty, let existing = runnerPane(host: "") {
            close(existing.name)
        }
        // Runner takes its own name and the home folder; the fields are the agent's.
        let trouble = kind == .runner ? addPane(kind: .runner, host: host, name: "")
                                      : addPane(kind: kind, host: host, name: name, directory: directory, unrestricted: ticked, unattended: kind == .deshi && unattended)
        if trouble == nil, Permissions.canAsk(kind) { _ = Permissions.remember(kind, ticked: ticked, unattended: unattended, in: state.unrestrictedFile) }
        return trouble
    }

    // MARK: the picker

    private var allRunnerModels: [RunnerFit] {
        if let local = runnerLocal { return [local.asFit] + runnerFits }
        return runnerFits
    }

    /// What the picker shows for the agent chosen and the host typed (`PickerSheet` on the Mac).
    private func fill(_ info: inout DojoPickerInfo, kind: HarnessKind, host rawHost: String, opening: Bool) {
        if opening { refreshRunner() }
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        info.note = strdup(LinuxModel.permissionNote(kind))
        info.can_ask = Permissions.canAsk(kind) ? 1 : 0
        info.ticked = Permissions.remembered(state.unrestrictedFile).contains(kind) ? 1 : 0
        info.recent_hosts = strdup(RecentHosts.load(state.hostsFile).joined(separator: "\n"))
        info.recent_folders = strdup(RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder).joined(separator: "\n"))
        let pane = runnerPane(host: "")
        info.runner_status = strdup(runnerStatus(pane))
        info.runner_warns = foreignServer || pane?.state == .exited ? 1 : 0
        // With a host in the form, the button starts Runner there (D12); the card is about this machine.
        if host.isEmpty {
            info.runner_button = strdup(pane == nil ? "Start Runner" : "Restart Runner")
            info.runner_enabled = !foreignServer ? 1 : 0
        } else {
            info.runner_button = strdup("Start Runner on \(host)")
            info.runner_enabled = runnerPane(host: host) == nil ? 1 : 0
        }
        let models = allRunnerModels
        info.fits = strdup(models.map { fit in
            let suffix = fit.spelling == RunnerLocalOverride.spelling ? "  \(fit.resident) GiB (local)" : "  \(fit.resident) GiB"
            return "\(fit.spelling)\t\(fit.id)\(suffix)"
        }.joined(separator: "\n"))
        let chosen = chosenSpelling
        info.chosen = strdup(chosen)
        let selectedFit = models.first { $0.spelling == chosen }
        let autoFlags = selectedFit?.flags ?? ""
        info.contexts = strdup(RunnerContext.presets.map { preset in
            "\(preset.value)\t\(RunnerContext.displayLabel(for: preset.value, autoFlags: autoFlags))"
        }.joined(separator: "\n"))
        info.context_label = strdup(RunnerContext.displayLabel(for: runnerContext, autoFlags: autoFlags))
        // D78: an override in place is explained first; with one Runner cannot use, that is all there is to say.
        let override = RunnerLocalOverride.note(in: state.runnerHome)
        let fitted = override?.warns == true ? nil : selectedFit.map {
            "\($0.resident) GiB resident, \(RunnerContext.effectiveFlags($0.flags, context: runnerContext))"
        }
        info.fit_note = strdup([override?.text, fitted].compactMap { $0 }.joined(separator: "\n"))
    }

    /// What the tickbox does, in plain words, for the agent chosen.
    private static func permissionNote(_ kind: HarnessKind) -> String {
        switch kind {
        case .claude:
            return "Unticked, Claude asks before it runs a command or edits a file. Ticked, it acts without asking. "
                + "Remembered for Claude."
        case .codex:
            return "Unticked, Codex keeps its approvals and its sandbox. Ticked, it acts without asking, outside the "
                + "sandbox. Remembered for Codex."
        case .pi:
            return "pi has no permission prompts: it runs its tools without asking, ticked or not."
        case .agy:
            return "Unticked, Antigravity keeps its own permission prompts, and in its Auto mode runs shell commands in its "
                + "sandbox. Ticked, it approves every tool request without asking and runs commands outside the sandbox. "
                + "Remembered for Antigravity."
        case .deshi:
            return Permissions.deshiNote
        case .runner, .shell:
            return ""
        }
    }

    /// The list's selection: active local override, else chosen roster model, else serving, else largest that fits.
    private var chosenSpelling: String {
        if runnerLocal?.active == true { return RunnerLocalOverride.spelling }
        // D78: an override Runner cannot read stands in the way of every model, so none is shown as chosen
        if RunnerLocalOverride.note(in: state.runnerHome)?.warns == true { return "" }
        if runnerFits.contains(where: { $0.spelling == runnerChoice }) { return runnerChoice }
        if !runnerModel.isEmpty, let serving = runnerFits.first(where: { runnerModel.contains($0.stem) }) { return serving.spelling }
        return allRunnerModels.first?.spelling ?? ""
    }

    /// One line on Runner: starting in a pane, serving (in a pane or started outside), or not running.
    private func runnerStatus(_ pane: Bus.Info?) -> String {
        if let pane, pane.state == .exited {
            return "Runner stopped in \(pane.name); its log says why."
        }
        if let pane, pane.state != .running {
            let what = pane.model.isEmpty ? "picking a model that fits" : pane.model
            return "Starting in \(pane.name): \(what). Deshi and pi panes can use it once it listens."
        }
        if foreignServer {
            return "\(servedBy) is serving \(runnerModel) on 127.0.0.1:8080, started outside the app; Deshi and pi panes use it as it is. Stop it to let Runner serve."
        }
        if !runnerModel.isEmpty {
            let whereFrom = pane.map { " in \($0.name)" } ?? ", started outside the app"
            return "Serving \(runnerModel)\(whereFrom), for Deshi and pi panes."
        }
        if let pane { return "Up in \(pane.name), waiting for it to answer." }
        return "Not running. A Runner pane fetches Runner if needed and serves a model that fits this machine, for Deshi and pi panes."
    }

    /// Asks Runner what it serves and reads what the start script found to fit, for the picker, which is
    /// told once the answer is in.
    private func refreshRunner() {
        runnerFits = RunnerFit.parse((try? String(contentsOf: state.runnerHome.appendingPathComponent("fits"), encoding: .utf8)) ?? "")
        runnerLocal = RunnerLocalOverride.load(in: state.runnerHome)
        runnerChoice = ((try? String(contentsOf: state.runnerHome.appendingPathComponent("model"), encoding: .utf8)) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        runnerContext = RunnerContext.load(state.runnerHome.appendingPathComponent("context"))
        // A launch proof asks no server of the owner's.
        guard !smoke else { return }
        Task {
            let served = await Launcher.fetchServed()
            runnerModel = served?.model ?? ""
            servedBy = served?.serverName ?? ""
            if let app { dojo_app_refresh_picker(app) }
        }
    }

    /// Selects `spelling` in the picker (remembers it for Start/Restart Runner; parks or restores local override).
    private func chooseRunnerModel(_ spelling: String) {
        try? FileManager.default.createDirectory(at: state.runnerHome, withIntermediateDirectories: true)
        if spelling == RunnerLocalOverride.spelling {
            RunnerLocalOverride.setActive(true, in: state.runnerHome)
        } else {
            RunnerLocalOverride.setActive(false, in: state.runnerHome)
            try? (spelling + "\n").write(to: state.runnerHome.appendingPathComponent("model"), atomically: true, encoding: .utf8)
            runnerChoice = spelling
        }
        runnerLocal = RunnerLocalOverride.load(in: state.runnerHome)
    }

    /// Selects a Runner context override (empty string restores Auto).
    private func chooseRunnerContext(_ context: String) {
        RunnerContext.save(context, to: state.runnerHome.appendingPathComponent("context"))
        runnerContext = RunnerContext.load(state.runnerHome.appendingPathComponent("context"))
    }

    /// Adds a pane and starts its harness. Returns a message for the picker when the input is not usable.
    /// `directory` is the start folder: here it must exist (~ is expanded); on a host it is passed as typed.
    @discardableResult
    func addPane(kind: HarnessKind, host rawHost: String, name rawName: String, directory rawDirectory: String = "",
                 unrestricted: Bool = false, unattended: Bool = false, session: String? = nil, reopened: Bool = false, claiming saved: String? = nil, issue: IssueLink? = nil) -> String? {
        let (unrestricted, unattended) = Permissions.launchModes(kind, unrestricted: unrestricted, unattended: unattended)
        guard let app else { return "The window is not up yet." }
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
        let pane = LinuxPane(app: app, name: name, kind: kind, local: host.isEmpty)
        pane.onExit = { [weak self, weak pane] _ in if let pane { self?.bus.setState(pane.paneName, .exited) } }
        pane.onClose = { [weak self, weak pane] in if let pane { self?.close(pane.paneName) } }
        pane.onFocused = { [weak self] in
            self?.syncRunnerStatusScope()
            self?.markSeen()
        }
        pane.onRename = { [weak self, weak pane] new in
            guard let self, let pane else { return nil }
            return self.rename(pane.paneName, to: new)
        }
        pane.onSwap = { [weak self, weak pane] other in
            guard let self, let pane else { return }
            self.swap(other.paneName, with: pane.paneName)
        }
        pane.onMenu = { [weak self, weak pane] in
            guard let self, let pane else { return (false, false, false, [], []) }
            let info = self.bus.info(pane.paneName)
            return (pane.kind.isAgent, info?.role == "coordinator", info?.role == "worker",
                    self.items.map(\.name).filter { $0 != pane.paneName }, info?.reads ?? [])
        }
        pane.onCoordinator = { [weak self, weak pane] make in
            guard let self, let pane else { return }
            self.markCoordinator(make ? pane.paneName : nil)
        }
        pane.onSetRead = { [weak self, weak pane] other, allowed in
            guard let self, let pane else { return }
            self.setRead(pane.paneName, of: other, allowed: allowed)
        }
        if let issue { pane.link(issue.id) { [weak self] in self?.revealIssue(issue) } }
        pane.onReopen = { [weak self, weak pane] in
            guard let self, let pane, let item = self.items.first(where: { $0.pane === pane }) else { return }
            self.reopen(item)
        }
        pane.onClipboard = { [weak self] text in
            if let app = self?.app { dojo_app_set_clipboard(app, text) }
        }
        if fontSize != LinuxModel.defaultTextSize { pane.setTextSize(fontSize) }
        // The bus holds relayed messages while the owner types in the pane and while unsent text sits there.
        pane.onOwnerInput = { [weak self, weak pane] key in if let pane { self?.bus.noteOwnerInput(pane.paneName, key) } }
        pane.onSendNow = { [weak self, weak pane] in if let pane { self?.bus.sendNow(pane.paneName) } }
        let token = bus.add(name: name, kind: kind, host: host, unrestricted: unrestricted, io: pane)
        tokens[name] = token
        if !host.isEmpty { _ = RecentHosts.remember(host, in: state.hostsFile) }
        if !directory.isEmpty { _ = RecentHosts.remember(directory, in: state.foldersFile, valid: RecentHosts.isFolder) }
        items.append(Item(name: name, kind: kind, unrestricted: unrestricted, unattended: unattended, pane: pane, issue: issue, directory: directory))
        if let session { bus.setSession(name, session) }
        if let saved, let index = lastPanes.firstIndex(where: { $0.name == saved }) { lastPanes.remove(at: index) }
        savePanes()
        showSaved()
        refreshHeaders()
        // After the window has laid the pane out, so the program starts on a terminal of the pane's own size.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self, weak pane] in
            guard let self, let pane else { return }
            Task { await self.launch(pane, kind: kind, host: host, token: token, directory: directory, unrestricted: unrestricted, unattended: unattended,
                                     saved: session, reopened: reopened) }
        }
        pane.focus()
        return nil
    }

    private func moveSession(_ binding: RunnerRoles.Binding, to target: RunnerRoles.Target) -> Bool {
        guard let item = items.first(where: { $0.runnerPaneID == binding.id }), item.name == binding.name,
              item.runnerTarget == binding.target, let session = bus.sessionId(item.name),
              tokens[item.name] != nil, bus.beginRunnerChange(item.name, session: session) else { return false }
        let terminal = item.pane
        let previous = terminal.onExit
        terminal.onExit = { [weak self, weak terminal] _ in
            guard let self, let terminal, let index = self.items.firstIndex(where: { $0.pane === terminal }) else { return }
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

    private func launch(_ pane: LinuxPane, kind: HarnessKind, host: String, token: String, directory: String, unrestricted: Bool, unattended: Bool,
                        saved: String?, reopened: Bool) async {
        var session = saved
        if kind == .pi {
            // Claude Code and Codex report their session through hooks; a pi that can take one is given it.
            let listed = host.isEmpty ? await piListsSession() : false
            guard items.contains(where: { $0.pane === pane }) else { return }
            session = Launcher.piSession(saved: saved, host: host, listed: listed, newId: UUID().uuidString.lowercased())
            bus.setSession(pane.paneName, session)
            savePanes()
        } else if kind == .deshi {
            session = saved ?? UUID().uuidString.lowercased()
            bus.setSession(pane.paneName, session)
            savePanes()
        }
        if Launcher.startsFresh(kind: kind, reopened: reopened, saved: saved, session: session),
           let index = items.firstIndex(where: { $0.pane === pane }) {
            items[index].startedFresh = true
            refreshHeaders()
        }
        // A smoke starts no coding agent and no Runner: what it checks of these panes is what the window shows.
        if smoke, kind != .shell { return }
        var model: String?
        var piRunnerURL: String?
        var runnerRole: String?
        if kind.usesRunner, host.isEmpty {
            let open = { self.items.contains(where: { $0.pane === pane }) }
            let choice: RunnerRoles.Choice = !smoke
                ? await runnerRoles.resolve(kind, stillOpen: open, loading: { self.bus.setModel(pane.paneName, $0) })
                : .legacy
            guard open() else { return }
            switch choice {
            case .legacy:
                let runner = await runnerForLocalPi()
                guard open() else { return }
                guard let runner else {
                    bus.setModel(pane.paneName, "Runner offline")
                    start(pane, Launcher.runnerOfflinePlan(kind: kind))
                    return
                }
                model = runner.model
                if runner.url != Launcher.runnerURL { piRunnerURL = runner.url }
                bus.setModel(pane.paneName, runner.model)
            case .blocked(let why):
                bus.setModel(pane.paneName, "Runner unavailable")
                start(pane, Launcher.runnerRoleError(why))
                return
            case .selected(let target):
                if let index = items.firstIndex(where: { $0.pane === pane }) {
                    items[index].runnerTarget = target
                    syncRunnerStatusScope()
                }
                runnerRole = target.role
                model = target.model
                piRunnerURL = target.url
                bus.setModel(pane.paneName, target.role.capitalized + " · " + target.model)
            }
        }
        // A local-runner pane on a host with a Dojo Runner pane uses that Runner, on Dojo's port there (D12).
        if kind.usesRunner, !host.isEmpty, runnerPane(host: host) != nil { piRunnerURL = Launcher.hostRunnerURL }
        // A remote host is asked which shell it runs commands in: cmd.exe (Windows) or a POSIX shell.
        var remoteShell = RemoteShell.posix
        var msysBash: String?
        var note: String?
        if !host.isEmpty {
            (remoteShell, msysBash, note) = await Launcher.probeRemoteShell(host: host)
            remoteShells[pane.paneName] = remoteShell
        }
        guard items.contains(where: { $0.pane === pane }) else { return }
        var remotePort: Int?
        if !host.isEmpty {
            remotePort = Launcher.remotePort(taken: Set(remotePorts.values))
            remotePorts[ObjectIdentifier(pane)] = remotePort
        }
        var runnerForward: Int?
        if kind == .runner, !host.isEmpty {
            guard let free = Launcher.runnerForwardPort(taken: Set(runnerForwards.values)) else {
                pane.feed(text: "No port in \(Launcher.runnerForwardPorts) is free here for this host's Runner.\r\n")
                return
            }
            runnerForward = free
            runnerForwards[ObjectIdentifier(pane)] = free
        }
        if let note { pane.feed(text: note + "\r\n\r\n") }
        start(pane, Launcher.plan(kind: kind, paneName: pane.paneName, host: host.isEmpty ? nil : host, port: port,
                                  token: token, runnerModel: model, loginShell: loginShell, remoteShell: remoteShell,
                                  directory: directory, unrestricted: unrestricted, unattended: unattended, remotePort: remotePort, session: session,
                                  runnerForward: runnerForward, runnerURL: piRunnerURL, runnerRole: runnerRole, msysBash: msysBash,
                                  runnerHome: state.runnerHome.path, issue: items.first { $0.pane === pane }?.issue))
    }

    private func start(_ pane: LinuxPane, _ plan: LaunchPlan) {
        let env = Launcher.paneEnvironment(from: ProcessInfo.processInfo.environment, adding: plan.environment)
        pane.startProcess(executable: plan.executable, args: plan.args,
                          environment: env.map { "\($0.key)=\($0.value)" }.sorted(),
                          currentDirectory: plan.directory ?? NSHomeDirectory())
    }

    /// Renames a pane. Returns a message for the header when the name is not usable.
    private func rename(_ name: String, to rawNew: String) -> String? {
        let new = rawNew.trimmingCharacters(in: .whitespaces).lowercased()
        guard let index = items.firstIndex(where: { $0.name == name }) else { return "no pane named '\(name)'" }
        if new == name { return nil }
        if let problem = paneNameProblem(new, excludingLive: [name]) { return problem }
        if let problem = bus.rename(name, to: new) { return problem }
        withdraw(name)
        tokens[new] = tokens.removeValue(forKey: name)
        remoteShells[new] = remoteShells.removeValue(forKey: name)
        items[index].name = new
        items[index].pane.paneName = new
        pendingReads[new] = pendingReads.removeValue(forKey: name)
        mapPendingReadTargets { $0 == name ? new : $0 }
        savePanes()
        refreshHeaders()
        return nil
    }

    /// Changes every pane's text size by `step` points, within 8 and 24; nil resets to the default.
    private func zoom(_ step: Double?) {
        fontSize = step.map { min(24, max(8, fontSize + $0)) } ?? LinuxModel.defaultTextSize
        if let app { dojo_app_set_font_size(app, fontSize) }
        for item in items { item.pane.setTextSize(fontSize) }
    }

    /// Panes whose harness is still running, for the quit confirmation. A smoke is never asked.
    private var livePanes: Int {
        smoke && !driven ? 0 : items.filter { bus.info($0.name)?.state != .exited }.count
    }

    /// Swaps two panes' places in the grid.
    private func swap(_ a: String, with b: String) {
        guard a != b, let i = items.firstIndex(where: { $0.name == a }), let j = items.firstIndex(where: { $0.name == b }) else { return }
        LinuxPane.swap(items[i].pane, items[j].pane)
        items.swapAt(i, j)
        savePanes()
    }

    func close(_ name: String, preservingPendingReads: Bool = false) {
        guard let item = items.first(where: { $0.name == name }) else { return }
        if !preservingPendingReads { discardPendingReads(for: name) }
        let id = ObjectIdentifier(item.pane)
        item.pane.remove()
        bus.remove(name)
        unseen.remove(id)
        withdraw(name)
        remotePorts[id] = nil
        runnerForwards[id] = nil
        tokens[name] = nil
        remoteShells[name] = nil
        items.removeAll { $0.name == name }
        // The keys go to a pane that is left, or the next key would reach no pane at all.
        items.last { $0.kind != .runner }?.pane.focus()
        syncRunnerStatusScope()
        savePanes()
    }

    /// Quitting, and the end of a smoke. The list stays: this is what the next launch offers to reopen.
    private func closeAll() {
        runnerRoles.quit()
        // The plan remembers the last look, and what the owner changed in the last seconds still goes out.
        plan?.leave()
        plan = nil
        timer?.cancel()
        timer = nil
        if let app, !smoke {
            var width: Int32 = 0, height: Int32 = 0, maximized: Int32 = 0
            dojo_app_get_size(app, &width, &height, &maximized)
            if width > 0, height > 0 { try? "\(width) \(height) \(maximized)\n".write(to: state.windowFile, atomically: true, encoding: .utf8) }
            dojo_app_hold_awake(app, 0, "")
        }
        keepingList = true
        for item in items { close(item.name) }
        keepingList = false
        server?.stop()
        server = nil
        live.remove()
        outside.off()
        bus.outsideToken = nil
    }

    /// The owner switched the outside route on or off: the token file and the bus follow within seconds.
    private func refreshOutside() {
        guard server != nil else { return }
        outside.refresh()
        bus.outsideToken = outside.token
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
        guard !keepingList, !smoke else { return }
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

    private func showSaved() {
        guard let app else { return }
        dojo_app_set_saved(app, lastPanes.isEmpty ? "" : "Saved panes waiting to reopen: \(lastPanes.count)")
    }

    /// The saved-pane button. Nothing reopens by itself. The coordinator mark and the read grants come back
    /// once every pane is open, since a grant names another pane.
    private func reopenLast() {
        let panes = lastPanes
        guard !panes.isEmpty else { return }
        var errors: [String] = []
        var restored: [SavedPane] = []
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
            if pane.coordinator, let trouble = bus.setCoordinator(pane.name) { errors.append("\(pane.name): \(trouble)") }
            for target in pane.mayRead {
                if let trouble = changeRead(pane.name, of: target, allowed: true) { errors.append("\(pane.name): \(trouble)") }
            }
        }
        errors += resolvePendingReads()
        keepingList = false
        let message = errors.joined(separator: " ")
        if !message.isEmpty || problem == reopenProblem { problem = message }
        reopenProblem = message
        // Preserve saved panes on disk when every pane failed to open.
        if !items.isEmpty { savePanes() }
        showSaved()
    }

    /// Only an explicit dismissal discards saved panes that have not opened.
    private func dismissLastPanes() {
        lastPanes = []
        pendingReads.removeAll()
        if problem == reopenProblem { problem = "" }
        reopenProblem = ""
        savePanes()
        showSaved()
    }

    /// While an agent runs the machine is kept from going to sleep by itself, as the Mac's PowerHold keeps
    /// idle sleep off; with none running it may sleep. The display is not held.
    private func syncPowerHold() {
        guard let app, !smoke else { return }
        let scope = PowerScope.scope(for: items.map { bus.info($0.name)?.state ?? .starting })
        dojo_app_hold_awake(app, scope == .runningPanes ? 1 : 0, scope.reason)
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
    private func markCoordinator(_ name: String?) {
        if let trouble = bus.setCoordinator(name) { problem = trouble }
        savePanes()
        refreshHeaders()
    }

    /// Lets the worker `name` read `target`, or no longer; a menu choice of the owner's.
    private func setRead(_ name: String, of target: String, allowed: Bool) {
        if let trouble = changeRead(name, of: target, allowed: allowed) { problem = trouble }
        savePanes()
        refreshHeaders()
    }

    /// A remote pane whose connection dropped can come back, if it has a session to come back to.
    private func canReopen(_ item: Item) -> Bool {
        guard let info = bus.info(item.name) else { return false }
        return info.state == .exited && !info.host.isEmpty && bus.sessionId(item.name) != nil
    }

    private func reopen(_ item: Item) {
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

    /// Listens on the bus port. A copy that was just quit may still hold the port for a moment, so a refused
    /// port is tried again for five seconds before it is a problem.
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

    // MARK: smoke

    /// D77: the window paints only while the screen is on and unshielded. A frame committed while it is off
    /// is never shown, and the compositor sends back every such frame's feedback at once when the screen comes
    /// on; past 1 MiB it cut the window off, and every pane with it. The panes run on either way.
    private func screenChanged(powerSaveMode: Int32, shielded: Bool) {
        guard let paints = screenPower.update(powerSaveMode: powerSaveMode, shielded: shielded) else { return }
        if let app { dojo_app_set_painting(app, paints ? 1 : 0) }
        syncRunnerStatusVisibility()
        let line = paints ? "Dojo: the screen is on; the window paints again.\n"
                          : "Dojo: the screen is off; the window paints again when it is on.\n"
        try? FileHandle.standardError.write(contentsOf: Data(line.utf8))
    }

    /// One shell pane waits for a line and answers `ok` and the line. The line is written to it as the bus
    /// writes; its screen must show the answer, as text the bus can read, and the pane must be seen to end.
    /// Then more panes open, and tabs, a rename, a swap and a Runner strip must hold (`proveTabs`). With
    /// SHOT=file.png a picture of the window is written at that point. Then the app quits: status 0 when
    /// all of it held.
    private func runSmoke() {
        if let trouble = addPane(kind: .shell, host: "", name: "smoke") {
            print("DOJO_SMOKE failed: \(trouble)")
            exit(1)
        }
        let deadline = Date().addingTimeInterval(15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.items.first?.pane.write(Array("dojo\n".utf8))
        }
        func check() {
            let info = bus.info("smoke")
            let shown = items.first?.pane.screenText().contains("ok dojo") == true
            if shown, info?.state == .exited {
                proveTabs()
            } else if Date() > deadline {
                print("DOJO_SMOKE failed: shown=\(shown) state=\(info?.state.rawValue ?? "none") screen=\(items.first?.pane.screenText() ?? "")")
                finish(1)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { check() }
            }
        }
        check()
    }

    /// More panes, and what the owner does with them: a tab shows its pane alone and All brings the grid
    /// back, a pane takes a new name on the bus, two panes swap places, and a Runner pane is a strip.
    private func proveTabs() {
        func fail(_ why: String) -> Never {
            print("DOJO_SMOKE failed: \(why)")
            finish(1)
        }
        for name in ["partner", "third"] {
            if let trouble = addPane(kind: .shell, host: "", name: name) { fail(trouble) }
        }
        guard let first = items.first?.pane, let app else { fail("no pane") }
        first.showAlone()
        guard first.isAlone, dojo_app_shows_one(app) != 0 else { fail("the pane's tab did not show it alone") }
        dojo_app_show_all(app)
        guard !first.isAlone, dojo_app_shows_one(app) == 0 else { fail("All did not bring the grid back") }
        if let trouble = rename("partner", to: "friend") { fail("rename: \(trouble)") }
        guard bus.names.contains("friend"), !bus.names.contains("partner") else { fail("the bus did not take the new name") }
        guard rename("third", to: "friend") != nil else { fail("a name in use was taken twice") }
        swap("smoke", with: "third")
        guard items.map(\.name) == ["third", "friend", "smoke"] else { fail("the swap left \(items.map(\.name))") }
        // The text size keys: every pane goes up a point and comes back.
        zoom(1)
        guard fontSize == LinuxModel.defaultTextSize + 1 else { fail("the text did not grow") }
        zoom(nil)
        guard fontSize == LinuxModel.defaultTextSize else { fail("the text size did not come back") }
        // A shell is no agent: it cannot be the coordinator, and the bus says so.
        markCoordinator("friend")
        guard bus.coordinatorName == nil, !problem.isEmpty else { fail("a shell was made the coordinator") }
        problem = ""
        if let trouble = addPane(kind: .runner, host: "", name: "") { fail(trouble) }
        guard items.last?.kind == .runner else { fail("no Runner strip") }
        // once the window has laid it all out and the new panes' shells are up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [self] in
            // A line with a white background, as a harness paints behind a user's message, and the colours
            // that read worst on paper: the pane's shell says them back, for the picture.
            items.first { $0.name == "friend" }?.pane.write(Array("\u{1b}[48;2;255;255;255m a white band \u{1b}[0m and \u{1b}[32mgreen\u{1b}[0m \u{1b}[33myellow\u{1b}[0m \u{1b}[36mcyan\u{1b}[0m\n".utf8))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [self] in
            guard items.first(where: { $0.name == "friend" })?.pane.screenText().contains("a white band") == true else {
                fail("the second pane did not answer its line")
            }
            let env = ProcessInfo.processInfo.environment
            picture(env["SHOT"], of: "shot") { dojo_app_screenshot(app, $0) == 1 } then: { [self] in
                provePlan(env["PLAN_SHOT"]) { [self] in
                // The picker opens and closes; with PICKER=file.png a picture of it is written in between.
                dojo_app_open_picker(app)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                    picture(env["PICKER"], of: "picker") { dojo_app_screenshot_picker(app, $0) == 1 } then: { [self] in
                        // The picker keeps its size while a host is typed: the Runner button, which names
                        // the host, once grew with every character and the sheet with it.
                        var sizes: [[Int32]] = []
                        for host in ["", "b", "box", "user@a-rather-long-host-name.example.org"] {
                            var width: Int32 = 0, height: Int32 = 0
                            guard dojo_app_picker_size_with_host(app, host, &width, &height) == 1 else { fail("the picker was not open") }
                            sizes.append([width, height])
                        }
                        guard Set(sizes).count == 1 else { fail("the picker changed size as a host was typed: \(sizes)") }
                        dojo_app_close_picker(app)
                        proveScreenOff { [self] in
                            print("DOJO_SMOKE ok: a pane answered its line and ended, tabs, rename, swap, the Runner strip, the picker and the screen going off held, the bus on 127.0.0.1:\(port)")
                            finish(0)
                        }
                    }
                }
                }
            }
        }
    }

    /// With a plan in the window (DOJO_SMOKE_PLAN): its tab shows the plan and no pane, a picture of it is
    /// written with PLAN_SHOT=file.png, and All brings the panes back. Without a plan, nothing.
    private func provePlan(_ shot: String?, then done: @escaping () -> Void) {
        func fail(_ why: String) -> Never {
            print("DOJO_SMOKE failed: \(why)")
            finish(1)
        }
        guard let app, plan != nil else { return done() }
        dojo_app_show_plan(app)
        guard dojo_app_shows_plan(app) != 0, dojo_app_shows_one(app) == 0 else { fail("the plan's tab did not show the plan") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            picture(shot, of: "plan") { dojo_app_screenshot(app, $0) == 1 } then: { [self] in
                dojo_app_show_all(app)
                guard dojo_app_shows_plan(app) == 0, dojo_app_shows_one(app) == 0 else { fail("All did not bring the panes back from the plan") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { done() }
            }
        }
    }

    /// D77: the screen goes off and comes back, as the session bus says it. While it is off the window paints
    /// no frame, though a pane's program answers a line meanwhile and keeps its terminal's size; once it is on
    /// the window paints again.
    private func proveScreenOff(then done: @escaping () -> Void) {
        func fail(_ why: String) -> Never {
            print("DOJO_SMOKE failed: \(why)")
            finish(1)
        }
        if let trouble = addPane(kind: .shell, host: "", name: "screen") { fail(trouble) }
        guard let app, let pane = items.first(where: { $0.name == "screen" })?.pane else { fail("no pane for the screen") }
        // once the window has laid it out and the pane's program is up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [self] in
            let size = pane.programSize
            screenChanged(powerSaveMode: 3, shielded: false)
            // the frame that hides it is painted; from then on, none
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [self] in
                let before = dojo_app_frames(app)
                print("DOJO_SMOKE screen off")
                fflush(stdout)
                pane.write(Array("the screen is off\n".utf8))
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                    let painted = dojo_app_frames(app) - before
                    print("DOJO_SMOKE screen on")
                    fflush(stdout)
                    guard painted == 0 else { fail("the window painted \(painted) frames while the screen was off") }
                    guard pane.screenText().contains("ok the screen is off") else {
                        fail("the pane's answer did not arrive while the screen was off: \(pane.screenText().suffix(200))")
                    }
                    guard pane.programSize == size else { fail("a hidden pane's program saw its size change") }
                    screenChanged(powerSaveMode: 0, shielded: false)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
                        guard dojo_app_frames(app) > before else { fail("the window did not paint again") }
                        guard pane.programSize == size else { fail("the pane's program saw its size change") }
                        done()
                    }
                }
            }
        }
    }

    /// Writes a picture when a path is given, then goes on. A window in the middle of laying itself out has
    /// nothing to draw from for a moment, so the picture is tried again for two seconds before it is given up.
    private func picture(_ path: String?, of what: String, tries: Int = 10, _ write: @escaping (String) -> Bool,
                         then: @escaping () -> Void) {
        guard let path, !path.isEmpty else { return then() }
        if write(path) {
            print("DOJO_SMOKE \(what) \(path)")
            then()
        } else if tries > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [self] in
                picture(path, of: what, tries: tries - 1, write, then: then)
            }
        } else {
            print("DOJO_SMOKE could not write \(path)")
            then()
        }
    }

    private func finish(_ status: Int32) -> Never {
        closeAll()
        try? FileManager.default.removeItem(at: state.root)
        exit(status)
    }

    private static func userShell() -> String {
        if let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell {
            let path = String(cString: shell)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return "/bin/sh"
    }
}
