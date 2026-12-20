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
    struct Item: RestorablePane {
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
    private var displayedBadge: RunnerStatusLine.Badge?
    private var displayedStatusBusy = false
    private let server = DesktopBus()
    private var timer: DispatchSourceTimer?
    private var ticks = 0
    private lazy var launcher = PaneLauncher(roster: roster, roles: runnerRoles, port: port, loginShell: loginShell)
    private lazy var roster = PaneRoster(bus: bus)
    private var lastPanes: [SavedPane] { roster.waiting }
    private var reopenProblem = ""
    /// The text size every pane starts with: 10.5 points, as on the Mac.
    static let defaultTextSize = 10.5
    /// Every pane's text size, changed by the text size keys.
    private var fontSize = LinuxModel.defaultTextSize
    private let live: LiveState
    private lazy var outside = OutsideRoute(switchFile: state.outsideSwitch, tokenFile: state.outsideTokenFile, port: port)
    private var problem = "" { didSet { showProblem() } }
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
        callbacks.appearance = Int32(DojoAppearance.allCases.firstIndex(of: .load(from: state)) ?? 0)
        callbacks.palette_changed = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxModel.from(ctx).refreshHeaders() }
        }
        callbacks.appearance_changed = { ctx, choice in
            guard let ctx, DojoAppearance.allCases.indices.contains(Int(choice)) else { return }
            MainActor.assumeIsolated {
                let model = LinuxModel.from(ctx)
                do { try DojoAppearance.allCases[Int(choice)].save(to: model.state) }
                catch { model.problem = "Could not save appearance: \(error.localizedDescription)" }
            }
        }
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
                if group == LinuxModel.startPrimaryGroup { return tab.startPrimary() }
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
        callbacks.runner_choice = { ctx, key, id in
            guard let ctx, let key, let id else { return }
            let (k, v) = (String(cString: key), String(cString: id))
            MainActor.assumeIsolated {
                guard let tab = LinuxModel.from(ctx).runnerTab else { return }
                if k == "model" { tab.chooseModel(v) } else if k == "context" { tab.chooseContext(v) }
                else { tab.browse(k, v) }
            }
        }
        callbacks.runner_card_action = { ctx, id in
            guard let ctx, let id else { return }
            let v = String(cString: id)
            MainActor.assumeIsolated { LinuxModel.from(ctx).runnerTab?.localAction(v) }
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

    /// Also checked when the folder chooser returns, in case another pane opened meanwhile.
    private func showExistingWorker(_ link: IssueLink) -> Bool {
        switch link.worker(open: items.map({ ($0.name, $0.issue) }), saved: lastPanes) {
        case .new: return false
        case .focus(let name):
            problem = ""
            open(name)
        case .saved(let name):
            problem = "The saved pane \(name) is linked to \(link.id). Choose Reopen to continue it."
        }
        return true
    }

    private func startWorker() {
        guard let plan, let item = plan.selectedItem() else {
            problem = "Select a Bocka item first."
            return
        }
        let link = IssueLink(id: item.id, store: item.store)
        guard !showExistingWorker(link) else { return }
        let recent = RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder)
        let path = IssueLink.suggest(repos: item.repos, recent: recent)
        plan.chooseCheckout(title: "Choose the checkout for \(item.id)", initial: path) { [weak self] path in
            MainActor.assumeIsolated {
                guard let self else { return }
                guard self.plan?.selectedItem() == item else { self.problem = "The selected plan item changed."; return }
                guard !self.showExistingWorker(link) else { return }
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
        dojo_app_set_plan(app, plan.bar, plan.content, plan.mark(size: 24))
    }

    /// The Runner tab, for the control program beside this program. Where there is none the window
    /// has no such tab, and nothing here runs. Nothing is asked now either: the look waits for the tab to be
    /// opened or its Refresh to be pressed (`RunnerTab`), and this only draws the rows it has.
    private func addRunnerTab(_ app: OpaquePointer) {
        guard let tab = RunnerTab(beside: RunnerControl.ownProgram(), roles: smoke && !driven ? nil : runnerRoles, preferences: state) else { return }
        runnerTab = tab
        // GTK can map the window before the activation callback creates the tab.
        syncRunnerStatusVisibility()
        tab.onLocalChange = { [weak self, weak tab] in
            guard let self, let app = self.app, let tab else { return }
            self.drawCard(app, tab.localView)
        }
        tab.onChange = { [weak self, weak tab] in
            guard let self, let app = self.app, let tab else { return }
            self.drawCard(app, tab.localView)
            // What a press below brought back is shown: the advanced controls open for it.
            if !tab.groups.isEmpty && self.drawnGroupCount == 0 { dojo_app_runner_advanced(app, 1) }
            self.drawnGroupCount = tab.groups.count
            dojo_app_runner_clear(app)
            if tab.canManage && !tab.looking {
                dojo_app_runner_action(app, tab.groups.isEmpty ? "Manage server settings" : "Refresh server settings", -1, -1)
                dojo_app_runner_action(app, "Start default model", LinuxModel.startPrimaryGroup, 1)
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
        // The card's parts are there now: drawn first here, and again when they change.
        drawCard(app, tab.localView)
    }

    // MARK: the Runner tab's card

    /// The card's two parts as last drawn: each is drawn again only when it changed, so that a reading leaves an
    /// open list as it is. The first is Primary's header and the meters, the second the model setup and the list.
    private struct CardMemory: Equatable {
        let header: RunnerLocalView.Studio.Header
        let meters: [RunnerLocalView.Studio.Meter]
        let note: RunnerLocalView.Line?
    }
    private var drawnDiagnostics = ""
    private var drawnTransfers: [RunnerLocalView.Studio.Transfer] = []
    private struct CardControls: Equatable {
        let modelFolder, cacheFolder: URL?
        let downloadNotice: String?
        let browser: RunnerLocalView.Studio.Browser
        let command: String?
        let setup: RunnerLocalView.Studio.Setup
        let list: [RunnerLocalView.Studio.Model]
        let count: String
        let modelsNote: RunnerLocalView.Line?
        let models, contexts: [RunnerLocalView.Option]
        let model: String?
        let context: String
        let preview: [RunnerLocalView.Line]
        let note: String?
        let receipt: [String]
    }
    private var drawnPlayback: [RunnerLocalView.Action] = []
    private var drawnMemory: CardMemory?
    private var drawnControls: CardControls?
    private var drawnGroupCount = 0

    private static func tone(_ tone: RunnerLocalView.Line.Tone, small: Bool = false) -> Int32 {
        switch tone {
        case .plain: return small ? 7 : 0
        case .muted: return 1
        case .warn: return 2
        }
    }

    private static func tone(_ mood: RunnerLocalView.Studio.Mood) -> Int32 {
        switch mood {
        case .good: return 4
        case .plain: return 0
        case .muted: return 1
        case .warn: return 2
        }
    }

    /// The Studio layout of the card: the core says every word and fraction; this places them.
    private func drawCard(_ app: OpaquePointer, _ view: RunnerLocalView) {
        let studio = view.studio
        let memory = CardMemory(header: studio.header, meters: studio.meters, note: view.readingsNote)
        if memory != drawnMemory {
            drawnMemory = memory
            dojo_app_runner_card_begin(app, 0)
            let mood: Int32 = studio.header.mood == .muted ? 1 : studio.header.mood == .warn ? 2 : 0
            dojo_app_runner_card_title(app, studio.header.title, studio.header.state ?? "", mood, studio.header.detail)
            dojo_app_runner_card_push(app, 1)
            for meter in studio.meters {
                dojo_app_runner_card_push(app, 0)
                dojo_app_runner_card_heading(app, meter.title, meter.total ?? "", 3, 1)
                dojo_app_runner_card_figure(app, meter.figure ?? "–", meter.figure == nil ? "not available" : meter.unit)
                var parts = meter.segments.map { segment -> Int32 in
                    switch segment.part {
                    case .runner: return 0
                    case .other: return 1
                    case .used: return 2
                    }
                }
                var fractions = meter.segments.map(\.fraction)
                dojo_app_runner_card_meter(app, &parts, &fractions, Int32(parts.count), meter.estimate ?? -1, meter.estimateFits ? 1 : 0,
                                           meter.segments.isEmpty ? 0 : 1)
                for item in meter.legend {
                    dojo_app_runner_card_legend(app, item.part == .runner ? 0 : item.part == .other ? 1 : 2, item.text)
                }
                for note in meter.notes { dojo_app_runner_card_line(app, note.text, Self.tone(note.tone, small: true)) }
                dojo_app_runner_card_pop(app)
            }
            dojo_app_runner_card_pop(app)
            if let note = view.readingsNote { dojo_app_runner_card_line(app, note.text, Self.tone(note.tone)) }
        }
        if studio.playback != drawnPlayback {
            drawnPlayback = studio.playback
            for action in drawnPlayback { dojo_app_runner_card_action(app, action.id, action.title, action.enabled ? 1 : 0) }
        }
        func drawTransfers(create: Bool) {
            guard create || drawnTransfers != studio.transfers else { return }
            drawnTransfers = studio.transfers
            dojo_app_runner_transfers(app, create ? 1 : 0)
            for item in drawnTransfers {
                dojo_app_runner_transfer(app, item.title, item.detail, item.fraction ?? -1)
            }
        }
        func drawDiagnostics(create: Bool) {
            guard create || drawnDiagnostics != studio.diagnostics else { return }
            drawnDiagnostics = studio.diagnostics
            dojo_app_runner_diagnostics(app, drawnDiagnostics, create ? 1 : 0)
        }
        let controls = CardControls(modelFolder: studio.modelFolder, cacheFolder: studio.cacheFolder,
                                    downloadNotice: studio.downloadNotice, browser: studio.browser, command: studio.command, setup: studio.setup, list: studio.models, count: studio.modelsCount, modelsNote: view.modelsNote,
                                    models: view.models, contexts: view.contexts, model: view.model, context: view.context,
                                    preview: view.preview, note: view.note, receipt: view.receipt)
        guard controls != drawnControls else {
            drawTransfers(create: false)
            drawDiagnostics(create: false)
            return
        }
        let catalogOffset = drawnControls?.browser.scrollKey == studio.browser.scrollKey ? dojo_app_runner_catalog_offset(app) : 0
        drawnControls = controls
        dojo_app_runner_card_begin(app, 1)
        func choice(_ key: String, _ options: [RunnerLocalView.Option], _ selected: String?) {
            guard !options.isEmpty else { return }
            var ids = options.map { strdup($0.id) }, titles = options.map { strdup($0.title) }
            defer { (ids + titles).forEach { free($0) } }
            let at = Int32(options.firstIndex { $0.id == selected } ?? -1)
            ids.withUnsafeMutableBufferPointer { idp in
                titles.withUnsafeMutableBufferPointer { tp in
                    idp.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: options.count) { i in
                        tp.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: options.count) { t in
                            dojo_app_runner_card_choice(app, key, "", i, t, Int32(options.count), at)
                        }
                    }
                }
            }
        }
        let setup = studio.setup
        let browser = studio.browser
        dojo_app_runner_card_push(app, 1)
        dojo_app_runner_card_push(app, 2)
        dojo_app_runner_card_push(app, 0)
        dojo_app_runner_card_heading(app, "MODEL SETUP", "", 5, 1)
        if let title = browser.selection {
            dojo_app_runner_card_push(app, 4)
            dojo_app_runner_card_push(app, 2)
            dojo_app_runner_card_heading(app, "Model", setup.modelHint, 3, Self.tone(setup.modelMood))
            if browser.discover, browser.variants.count > 1 {
                choice("variant", browser.variants, browser.selected)
            } else {
                dojo_app_runner_selection(app, title)
            }
            dojo_app_runner_card_pop(app)
            dojo_app_runner_card_push(app, 2)
            dojo_app_runner_card_heading(app, "Context", setup.contextHint, 3, 1)
            if browser.discover { choice("onlineContext", browser.contexts, browser.context) }
            else { choice("context", view.contexts, view.context) }
            dojo_app_runner_card_pop(app)
            dojo_app_runner_card_pop(app)
            dojo_app_runner_card_line(app, setup.explanation, 1)
            dojo_app_runner_card_heading(app, "Estimated load", setup.tilesNote, 3, 1)
            for tile in setup.tiles { dojo_app_runner_card_tile(app, tile.title, tile.figure) }
        }
        // What must not be missed stays in sight; Runner's answer in full is folded.
        for warning in setup.warnings { dojo_app_runner_card_line(app, warning.text, Self.tone(warning.tone)) }
        dojo_app_runner_card_push(app, 3)
        dojo_app_runner_card_line(app, setup.status, Self.tone(setup.statusMood))
        if let main = setup.primary { dojo_app_runner_card_action(app, main.id, main.title, main.enabled ? 1 : 0) }
        dojo_app_runner_card_pop(app)
        if !setup.details.isEmpty {
            dojo_app_runner_card_disclosure(app, "Fit details")
            for line in setup.details { dojo_app_runner_card_line(app, line.text, Self.tone(line.tone, small: true)) }
            dojo_app_runner_card_pop(app)
        }
        for action in setup.more { dojo_app_runner_card_action(app, action.id, action.title, action.enabled ? 1 : 0) }
        if !browser.discover {
            if let note = view.note { dojo_app_runner_card_line(app, note, 1) }
            for line in view.receipt { dojo_app_runner_card_line(app, line, 0) }
        }
        dojo_app_runner_card_pop(app)
        if let command = studio.command {
            dojo_app_runner_card_push(app, 0)
            dojo_app_runner_card_heading(app, "LAUNCH COMMAND", "Preview", 5, 1)
            dojo_app_runner_card_line(app, command, 8)
            dojo_app_runner_card_line(app, studio.commandNote, 1)
            dojo_app_runner_card_pop(app)
        }
        dojo_app_runner_card_push(app, 0)
        dojo_app_runner_card_heading(app, "RUNNER TELEMETRY", "", 5, 1)
        drawDiagnostics(create: true)
        dojo_app_runner_card_pop(app)
        dojo_app_runner_card_pop(app)
        dojo_app_runner_card_push(app, 0)
        func button(_ action: RunnerLocalView.Action) {
            dojo_app_runner_card_action(app, action.id, action.title, action.enabled ? 1 : 0)
        }
        if let cuda = setup.cuda {
            dojo_app_runner_card_action(app, cuda ? "cudaOff" : "cudaOn", "Enable CUDA where opt-in is required", 1)
            dojo_app_runner_card_line(app, "Applies to fit checks and new profiles. Models with automatic CUDA keep using it either way.", 1)
        }
        choice("tab", browser.tabs, browser.discover ? "discover" : "local")
        dojo_app_runner_search(app, browser.search)
        dojo_app_runner_card_push(app, 4)
        choice("family", browser.families, browser.family)
        choice("order", browser.orders, browser.order)
        dojo_app_runner_card_pop(app)
        drawTransfers(create: true)
        if let notice = studio.downloadNotice { dojo_app_runner_card_line(app, notice, 0) }
        for action in browser.transfers { button(action) }
        if !browser.discover {
            if let analyze = browser.analyze { button(analyze) }
            dojo_app_runner_card_heading(app, "LOCAL MODELS", studio.modelsCount, 5, 1)
            for model in studio.models {
                dojo_app_runner_card_model(app, model.id, model.title, model.detail, model.size, model.selected ? 1 : 0, model.mood == .warn ? 2 : 0)
            }
            if studio.models.isEmpty, let note = view.modelsNote {
                dojo_app_runner_card_line(app, note.text, Self.tone(note.tone))
            }
            if let folder = studio.modelFolder {
                dojo_app_runner_folder(app, "runner-card-folder", "Open selected model folder", folder.path)
            }
            if let folder = studio.cacheFolder, folder != studio.modelFolder {
                dojo_app_runner_folder(app, "runner-card-cacheFolder", "Open download cache", folder.path)
            }
            if browser.family != "All" {
                dojo_app_runner_card_line(app, "Analyze local files to identify any unknown model types.", 1)
            }
            if browser.analyze != nil { dojo_app_runner_card_action(app, "import", "Link existing GGUF…", 1) }
        } else {
            dojo_app_runner_card_heading(app, "DISCOVER", browser.count, 5, 1)
            dojo_app_runner_card_line(app, browser.hint, 1)
            for action in browser.checks { button(action) }
            if let notice = browser.notice { dojo_app_runner_card_line(app, notice, 0) }
            if !browser.rows.isEmpty { dojo_app_runner_catalog(app, catalogOffset, Int32(browser.rows.count)) }
            for item in browser.rows {
                dojo_app_runner_card_model(app, item.id, item.title, item.detail, item.size, item.selected ? 1 : 0, 0)
            }
            if !browser.rows.isEmpty { dojo_app_runner_card_pop(app) }
        }
        if browser.discover ? browser.rows.isEmpty : studio.models.isEmpty && !view.models.isEmpty {
            dojo_app_runner_card_line(app, "No matches. Try a different name or filter.", 1)
        }
        dojo_app_runner_card_pop(app)
        dojo_app_runner_card_pop(app)
    }

    /// The window is up: the tools, the lists, the bus and its server, as `AppModel.init` on the Mac.
    private func activated(_ app: OpaquePointer) {
        self.app = app
        addPlan(app)
        addRunnerTab(app)
        showProblem()
        // The tools come first, so the recent lists are read from the right folder.
        if !smoke, let trouble = ToolInstall.copy() { problem = trouble }
        roster.waiting = SavedPanes.load(state.panesFile)
        // D21.2: one line per bus operation, in the app's own folder (a smoke's is an isolated one).
        bus.record = BusRecord(directory: state.auditFolder)
        runnerRoles.sessionForReview = { [weak self] binding in self?.bus.sessionId(binding.name) }
        runnerRoles.reopen = { [weak self] binding, next in self?.moveSession(binding, to: next) ?? false }
        runnerRoles.protectDelivery(on: bus)
        if !(smoke && !driven) {
            runnerRoles.onStatusLine = { [weak self] _ in self?.renderRunnerStatus() }
        }
        bus.openItem = { [weak self] issue in
            self?.plan?.linkedItem(store: issue.store, id: issue.id)
        }
        bus.onStudioTurnEnded = { [weak self] name in
            self?.items.first { $0.name == name }?.pane.studioTurnEnded()
        }
        bus.onStudioEntry = { [weak self] name, entry in
            self?.items.first { $0.name == name }?.pane.receive(entry)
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
        server.start(bus: bus, port: port, paths: state) { [weak self] trouble in
            if let trouble { self?.problem = trouble }
        }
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
                    self.refreshOutside()
                }
            }
        }
        timer.resume()
        self.timer = timer
        if driven { runDriven() } else if smoke { runSmoke() }
    }

    /// One shell, or two rows of three for the resizing check. The driver reads the window ten times a second.
    private func runDriven() {
        let grid = ProcessInfo.processInfo.environment["DOJO_TEST_GRID"] == "1"
        for index in 1...(grid ? 6 : 1) {
            let name = grid ? "shell-\(index)" : "driven"
            if let trouble = addPane(kind: .shell, host: "", name: name) {
                print("DOJO_SMOKE failed: \(trouble)")
                exit(1)
            }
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
        for what in ["panesTab", "appearance", "themeSystem", "themeLight", "themeDark", "planTab", "runnerTab", "runnerRefresh", "runnerManage", "runnerChoice", "runnerSwitch", "runnerReview", "runnerSwitchConfirm", "runnerVersions", "runnerInstall", "runnerHub", "runnerModel", "runnerHeaders", "runnerDownload", "runnerLive", "runnerHistory", "runnerSettings", "runnerDetails", "runnerEdit", "runnerContext", "runnerMore", "runnerBack", "runnerOptions", "runnerCPU", "runnerSave", "runnerStartPrimary", "runnerStatus", "runnerStatusAction", "allTab", "visibleTab", "pane", "focusPane", "restoreGrid", "paneClose", "close", "issue", "runnerAdvanced",
                     "runnerCard:play", "runnerCard:pause", "runnerCard:stop", "runnerCard:cudaOn", "runnerCard:cudaOff",
                     "runnerCard:versions", "runnerCard:install", "runnerCard:cancelDownload", "runnerCard:local", "runnerCard:discover", "runnerCard:search", "runnerCard:variant", "runnerCard:run",
                     "runnerCard:checkOnline", "runnerCard:onlineContext", "runnerCard:retry", "runnerCard:confirmed", "runnerCard:import",
                     "runnerCard:list", "runnerCard:check", "runnerCard:checkAll", "runnerCard:stopChecks", "runnerCard:save",
                     "runnerCard:start", "runnerCard:model", "runnerCard:context", "runnerCard:row0", "runnerCard:row1",
                     "runnerCard:row2", "runnerCard:row3", "runnerCard:details", "runnerCard:MoE", "runnerCard:Dense", "runnerCard:All", "runnerCard:order",
                     "runnerCard:catalog", "runnerCard:download", "runnerCard:verifyCatalog", "runnerCard:folder", "runnerCard:cacheFolder"] {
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
            "dark": dojo_app_is_dark(app) != 0,
            "shown": dojo_app_shows_plan(app) != 0 ? "plan" : dojo_app_shows_runner(app) != 0 ? "runner" : "panes",
            "runnerRows": runnerTab?.rows.map(\.text) ?? [],
            "runnerGroups": runnerTab?.groups.map(\.title) ?? [],
            "runnerLooking": runnerTab?.looking ?? false,
            "runnerStatusLine": statusLineObject,
            "runnerBadge": String(cString: dojo_app_test_runner_badge(app)),
            "runnerAdvancedOpen": dojo_app_runner_advanced_open(app) != 0,
            "runnerCard": runnerTab.map { tab -> [String: Any] in
                let card = tab.localView
                return [
                    "status": card.status.text,
                    "bars": card.bars.map { bar -> [String: Any] in
                        ["title": bar.title, "runner": bar.runner ?? -1, "other": bar.other, "estimate": bar.estimate ?? -1,
                         "fits": bar.estimateFits, "drawn": bar.drawn, "lines": bar.lines.map(\.text)]
                    },
                    "readings": card.readingsNote?.text ?? "",
                    "disk": card.disk?.text ?? "",
                    "modelsNote": card.modelsNote?.text ?? "",
                    "models": card.models.map(\.title),
                    "model": card.model ?? "",
                    "contexts": card.contexts.map(\.title),
                    "context": card.context,
                    "preview": card.preview.map(\.text),
                    "actions": card.actions.map { ["id": $0.id, "title": $0.title, "enabled": $0.enabled] },
                    "note": card.note ?? "",
                    "receipt": card.receipt,
                    "transfers": card.studio.transfers.map {
                        ["title": $0.title, "detail": $0.detail, "fraction": $0.fraction ?? -1] as [String: Any]
                    },
                    "downloadNotice": card.studio.downloadNotice ?? "",
                    "command": drawnControls?.command ?? "",
                    "diagnostics": drawnDiagnostics,
                    "catalogOffset": dojo_app_runner_catalog_offset(app),
                    "catalog": card.studio.browser.rows.map(\.title),
                    "studio": [
                        "header": [card.studio.header.title, card.studio.header.state ?? "", card.studio.header.detail],
                        "meters": card.studio.meters.map { m -> [String: Any] in
                            ["title": m.title, "figure": m.figure ?? "", "total": m.total ?? "", "legend": m.legend.map(\.text),
                             "estimate": m.estimate ?? -1, "notes": m.notes.map(\.text)]
                        },
                        "tiles": card.studio.setup.tiles.map { $0.title + " " + $0.figure },
                        "warnings": card.studio.setup.warnings.map(\.text),
                        "details": card.studio.setup.details.map(\.text),
                        "status": card.studio.setup.status,
                        "primary": card.studio.setup.primary.map { ["id": $0.id, "enabled": $0.enabled] } ?? NSNull(),
                        "models": card.studio.models.map { [$0.title, $0.detail, $0.size, $0.selected ? "selected" : ""] },
                    ] as [String: Any],
                ]
            } ?? NSNull(),
            "panes": items.count,
            "live": livePanes,
            "started": items.filter { $0.pane.processID > 0 }.count,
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
    private static func warningInk(dark: Bool) -> String { dark ? "#FFA081" : "#8C3A21" }

    static func permissionBadge(_ kind: HarnessKind, unrestricted: Bool, unattended: Bool, dark: Bool = false) -> String? {
        let coralInk = warningInk(dark: dark)
        if unattended { return toned("unattended", coralInk) }
        return Permissions.unrestricted(kind, ticked: unrestricted) ? toned("unrestricted", coralInk) : nil
    }

    /// The words after the name, as the Mac's header has them: what the pane is and where, its role, whether
    /// it acts without asking, its folder and its model. Its label is a capsule of its own (`showLabel`).
    private func words(_ item: Item, _ info: Bus.Info?) -> String {
        let dark = app.map { dojo_app_is_dark($0) != 0 } ?? false
        let coralInk = Self.warningInk(dark: dark)
        let tealInk = dark ? "#51D5BA" : "#0B5E54"
        var parts: [String] = []
        parts.append(LinuxModel.escaped(item.kind.title))
        parts.append(LinuxModel.escaped(info?.host.isEmpty == false ? info!.host : "local"))
        if info?.role == "coordinator" {
            parts.append(LinuxModel.toned("coordinator", tealInk))
        } else if let reads = info?.reads, !reads.isEmpty {
            parts.append(LinuxModel.escaped(reads.count == 1 ? "reads \(reads[0])" : "reads \(reads.count) panes"))
        }
        if let badge = LinuxModel.permissionBadge(item.kind, unrestricted: item.unrestricted, unattended: item.unattended, dark: dark) {
            parts.append(badge)
        }
        if let warning = item.runnerTarget?.contextWarning(for: item.kind) {
            parts.append(LinuxModel.toned(warning, coralInk))
        }
        if item.startedFresh { parts.append(LinuxModel.toned("started fresh", coralInk)) }
        if !item.directory.isEmpty { parts.append(LinuxModel.escaped((item.directory as NSString).lastPathComponent)) }
        if let model = info?.model, !model.isEmpty { parts.append(LinuxModel.escaped(model)) }
        if let notice = info?.activity?.notice, bus.approval(item.name) == nil {
            parts.append(LinuxModel.toned(notice, coralInk))
        }
        if let progress = info?.progress {
            parts.append(LinuxModel.toned(progress.summary(maxActive: 40), tealInk))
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
                item.pane.setStrip(phase: LinuxModel.phase(info?.state), state: state, status: LinuxModel.status(info))
                // The log is open while Runner starts and closes once it serves; the owner's own click stands
                // until the state next changes.
                if item.logFor != state {
                    items[index].logFor = state
                    item.pane.setLogOpen(state != .running)
                }
            } else {
                item.pane.setHeader(name: item.name, words: words(item, info), note: note(info), state: state,
                                    stateWord: finishedUnseen(item) ? "finished" : state.rawValue,
                                    unseen: finishedUnseen(item), canReopen: canReopen(item))
                if item.kind == .deshi {
                    item.pane.showRequest(bus.approval(item.name), workspace: item.directory)
                }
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
        let badge = runnerRoles.statusBadge
        if displayedBadge != badge {
            displayedBadge = badge
            dojo_app_runner_badge(app, badge?.label ?? "", Int32(badge?.tone.rawValue ?? 0),
                                  badge?.detail ?? "Local Runner status and controls")
        }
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

    // MARK: panes

    /// The picker's Open: terminals only. The tick is remembered for the agent, as on the Mac (D21.1).
    private func picked(kind: HarnessKind, host: String, name: String, directory: String, unrestricted: Bool, unattended: Bool) -> String? {
        let ticked = Permissions.canAsk(kind) && unrestricted && !unattended
        // Runner starts from the Runner tab, on this computer and on an SSH host.
        guard kind != .runner else { return LocalRunner.refusal }
        let trouble = addPane(kind: kind, host: host, name: name, directory: directory, unrestricted: ticked, unattended: kind == .deshi && unattended)
        if trouble == nil, Permissions.canAsk(kind) { _ = Permissions.remember(kind, ticked: ticked, unattended: unattended, in: state.unrestrictedFile) }
        return trouble
    }

    // MARK: the picker

    /// What the picker shows for the agent chosen and the host typed (`PickerSheet` on the Mac).
    private func fill(_ info: inout DojoPickerInfo, kind: HarnessKind, host rawHost: String, opening: Bool) {
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        info.name_hint = strdup(roster.suggestedName(for: kind))
        info.note = strdup(Permissions.note(kind))
        info.can_ask = Permissions.canAsk(kind) ? 1 : 0
        info.ticked = Permissions.remembered(state.unrestrictedFile).contains(kind) ? 1 : 0
        info.recent_hosts = strdup(RecentHosts.load(state.hostsFile).joined(separator: "\n"))
        info.recent_folders = strdup(RecentHosts.load(state.foldersFile, valid: RecentHosts.isFolder).joined(separator: "\n"))
        info.runner_line = strdup(LocalRunner.pickerLine(kind: kind, host: host, controller: runnerTab != nil))
    }

    // MARK: Runner tab

    /// The Runner tab's own controls, told apart from the Manage rows by their group.
    static let startPrimaryGroup: Int32 = -2

    /// Adds a pane and starts its harness. Returns a message for the picker when the input is not usable.
    /// `directory` is the start folder: here it must exist (~ is expanded); on a host it is passed as typed.
    @discardableResult
    func addPane(kind: HarnessKind, host rawHost: String, name rawName: String, directory rawDirectory: String = "",
                 unrestricted: Bool = false, unattended: Bool = false, session: String? = nil, reopened: Bool = false, claiming saved: String? = nil, issue: IssueLink? = nil) -> String? {
        let (unrestricted, unattended) = Permissions.launchModes(kind, unrestricted: unrestricted, unattended: unattended)
        guard let app else { return "The window is not up yet." }
        let opening: PaneRoster.Opening
        do {
            opening = try roster.opening(kind, host: rawHost, name: rawName, directory: rawDirectory, claiming: saved, issue: issue)
        } catch { return error.reason }
        let (host, name, directory, linked) = (opening.host, opening.name, opening.directory, opening.issue)
        let pane = LinuxPane(app: app, name: name, kind: kind, local: host.isEmpty)
        pane.studioBus = bus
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
        pane.onDecision = { [weak self, weak pane] id, choice in
            guard let self, let pane else { return }
            if self.bus.decide(pane.paneName, card: id, choice: choice), choice == nil { pane.focus() }
        }
        pane.review = { [weak self, weak pane] in
            guard let self, let pane, let item = self.items.first(where: { $0.pane === pane }),
                  let review = self.bus.deshiReview(item.name, issue: item.issue, target: item.runnerTarget) else { return nil }
            return (self.bus, review, item.directory)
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
        let token = bus.add(name: name, kind: kind, host: host, unrestricted: unrestricted, assignment: linked?.assignment, io: pane)
        if !host.isEmpty { _ = RecentHosts.remember(host, in: state.hostsFile) }
        if !directory.isEmpty { _ = RecentHosts.remember(directory, in: state.foldersFile, valid: RecentHosts.isFolder) }
        items.append(Item(name: name, kind: kind, unrestricted: unrestricted, unattended: unattended, pane: pane, issue: linked, directory: directory))
        if let session { bus.setSession(name, session) }
        savePanes()
        showSaved()
        refreshHeaders()
        // After the window has laid the pane out, so the program starts on a terminal of the pane's own size.
        pane.whenSized { [weak self, weak pane] in
            guard let self, let pane else { return }
            Task { await self.launch(pane, token: token, reopened: reopened) }
        }
        pane.focus()
        return nil
    }

    private func moveSession(_ binding: RunnerRoles.Binding, to target: RunnerRoles.Target) -> Bool {
        guard let item = items.first(where: { $0.runnerPaneID == binding.id }), item.name == binding.name,
              item.runnerTarget == binding.target, let session = bus.sessionId(item.name),
              bus.beginRunnerChange(item.name, session: session) else { return false }
        let terminal = item.pane
        let previous = terminal.onExit
        terminal.onExit = { [weak self, weak terminal] _ in
            guard let self, let terminal, let index = self.items.firstIndex(where: { $0.pane === terminal }) else { return }
            terminal.onExit = previous
            let current = self.items[index]
            guard let token = self.bus.finishRunnerChange(current.name) else {
                self.bus.setState(current.name, .exited)
                return
            }
            self.items[index].runnerTarget = target
            self.syncRunnerStatusScope()
            self.bus.setModel(current.name, target.role.capitalized + " · " + target.model)
            let plan = Launcher.plan(kind: current.kind, paneName: current.name, host: nil, port: self.port,
                                     token: token, runnerModel: target.model, loginShell: self.loginShell,
                                     directory: current.directory, unrestricted: current.unrestricted, unattended: current.unattended,
                                     session: session, runnerURL: target.url, runnerRole: target.role, issue: current.issue)
            self.start(terminal, plan)
        }
        terminal.terminate()
        return true
    }

    private func launch(_ terminal: LinuxPane, token: String, reopened: Bool) async {
        guard let item = items.first(where: { $0.pane === terminal }) else { return }
        let preview = smoke && item.kind != .shell
        let plan = await launcher.prepare(terminal, pane: roster.saved(item), token: token, reopened: reopened,
                                          previewOnly: preview, dark: app.map { dojo_app_is_dark($0) != 0 } ?? false) { update in
            guard let index = items.firstIndex(where: { $0.pane === terminal }) else { return }
            switch update {
            case .session: savePanes()
            case .startedFresh:
                items[index].startedFresh = true
                refreshHeaders()
            case .target(let target):
                items[index].runnerTarget = target
                syncRunnerStatusScope()
            case .remoteShell: break
            case .note(let text): terminal.feed(text: text)
            }
        }
        if let plan { start(terminal, plan) }
    }

    private func start(_ pane: LinuxPane, _ plan: LaunchPlan) {
        var env = bus.launchEnvironment(plan, from: ProcessInfo.processInfo.environment) { [weak pane] in
            pane?.processID ?? 0
        }
        env["DOJO_STUDIO"] = pane.kind.usesRunner && bus.info(pane.paneName)?.host == "" ? "1" : nil
        pane.startProcess(executable: plan.executable, args: plan.args,
                          environment: env.map { "\($0.key)=\($0.value)" }.sorted(),
                          currentDirectory: plan.directory ?? NSHomeDirectory())
    }

    /// Renames a pane. Returns a message for the header when the name is not usable.
    private func rename(_ name: String, to rawNew: String) -> String? {
        let new = rawNew.trimmingCharacters(in: .whitespaces).lowercased()
        guard let index = items.firstIndex(where: { $0.name == name }) else { return "no pane named '\(name)'" }
        if new == name { return nil }
        if let problem = roster.nameProblem(new, excluding: name) { return problem }
        if let problem = bus.rename(name, to: new) { return problem }
        withdraw(name)
        items[index].name = new
        items[index].pane.paneName = new
        roster.renamed(name, to: new)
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
        if !preservingPendingReads { roster.closed(name) }
        let id = ObjectIdentifier(item.pane)
        item.pane.remove()
        bus.remove(name)
        unseen.remove(id)
        withdraw(name)
        launcher.closed(item.pane)
        items.removeAll { $0.name == name }
        // The keys go to a pane that is left, or the next key would reach no pane at all.
        items.last { $0.kind != .runner }?.pane.focus()
        syncRunnerStatusScope()
        savePanes()
    }

    /// Quitting, and the end of a smoke. The list stays: this is what the next launch offers to reopen.
    private func closeAll() {
        // The driven check reads widget positions. Stop before GTK destroys those widgets.
        drivenTimer?.cancel()
        drivenTimer = nil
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
            var recovered = false
            for item in items {
                if CodexResume.recover(item.name, bus: bus, lookup: {
                    CodexResume.session(pid: item.pane.processID)
                }) { recovered = true }
            }
            if recovered { savePanes() }
        }
        roster.preservingList { for item in items { close(item.name) } }
        server.stop()
        live.remove()
        outside.off()
        bus.outsideToken = nil
    }

    /// The owner switched the outside route on or off: the token file and the bus follow within seconds.
    private func refreshOutside() {
        guard server.active else { return }
        outside.refresh()
        bus.outsideToken = outside.token
    }

    // MARK: reopening

    private func savePanes() {
        guard !roster.keepingList, !smoke else { return }
        SavedPanes.save(roster.snapshot(items), to: state.panesFile)
    }

    private func showSaved() {
        guard let app else { return }
        dojo_app_set_saved(app, lastPanes.isEmpty ? "" : "Saved panes waiting to reopen: \(lastPanes.count)")
    }

    private func restore(_ pane: SavedPane, claiming: String? = nil) -> String? {
        addPane(kind: pane.kind, host: pane.host, name: pane.name, directory: pane.directory,
                unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session,
                reopened: true, claiming: claiming, issue: pane.issue)
    }

    private func reopenLast() {
        guard !lastPanes.isEmpty else { return }
        let message = roster.reopen { restore($0, claiming: $0.name) }
        if !message.isEmpty || problem == reopenProblem { problem = message }
        reopenProblem = message
        // Preserve saved panes on disk when every pane failed to open.
        if !items.isEmpty { savePanes() }
        showSaved()
    }

    /// Only an explicit dismissal discards saved panes that have not opened.
    private func dismissLastPanes() {
        roster.dismiss()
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

    /// Marks `name` as the coordinator, or none with nil; a menu choice of the owner's.
    private func markCoordinator(_ name: String?) {
        if let trouble = bus.setCoordinator(name) { problem = trouble }
        savePanes()
        refreshHeaders()
    }

    /// Lets the worker `name` read `target`, or no longer; a menu choice of the owner's.
    private func setRead(_ name: String, of target: String, allowed: Bool) {
        if let trouble = roster.setRead(name, of: target, allowed: allowed) { problem = trouble }
        savePanes()
        refreshHeaders()
    }

    /// A remote pane whose connection dropped can come back, if it has a session to come back to.
    private func canReopen(_ item: Item) -> Bool {
        roster.canReconnect(item.name)
    }

    private func reopen(_ item: Item) {
        guard canReopen(item) else { return }
        if let trouble = roster.reconnect(item, replace: { pane in
            close(pane.name, preservingPendingReads: true)
            return restore(pane)
        }) { problem = trouble }
        savePanes()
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
    /// Then more panes open, and tabs, a rename, a swap and Runner pane refusal must hold (`proveTabs`). With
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
    /// back, a pane takes a new name on the bus, two panes swap places, and Runner panes stay unavailable.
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
        for host in ["", "smoke-host"] {
            guard addPane(kind: .runner, host: host, name: "") == LocalRunner.refusal, items.last?.kind != .runner else {
                fail("a Runner pane opened outside Runner control")
            }
        }
        // once the window has laid it all out and the new panes' shells are up
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) { [self] in
            // A line with a white background, as a harness paints behind a user's message, and the colours
            // with the least contrast: the pane's shell says them back, for the picture.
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
                        // The picker keeps its size while a host is typed: a line that names the host once
                        // grew with every character and the sheet with it.
                        var sizes: [[Int32]] = []
                        for host in ["", "b", "box", "user@a-rather-long-host-name.example.org"] {
                            var width: Int32 = 0, height: Int32 = 0
                            guard dojo_app_picker_size_with_host(app, host, &width, &height) == 1 else { fail("the picker was not open") }
                            sizes.append([width, height])
                        }
                        guard Set(sizes).count == 1 else { fail("the picker changed size as a host was typed: \(sizes)") }
                        dojo_app_close_picker(app)
                        proveScreenOff { [self] in
                            print("DOJO_SMOKE ok: a pane answered its line and ended, tabs, rename, swap, Runner pane refusal, the picker and the screen going off held, the bus on 127.0.0.1:\(port)")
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
