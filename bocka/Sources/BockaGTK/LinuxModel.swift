import BockaCore
import CBockaGTK
import Foundation

enum SidebarEntry: Hashable {
    case ready
    case inProgress
    case needsYou
    case project(String)
    case completed(String)
    case note(String)
}

struct OutlineRow {
    var item: Item
    var depth: Int
    var hasChildren: Bool
    var id: String { item.id }
}

struct UnsavedQuestion: Equatable {
    var ids: [String]
    var text: String
}

struct Draft: Equatable {
    var title: String
    var size: String
    var body: String
    var runsOn: String
    var repos: String
}

final class DraftForm {
    var draft: Draft?
    var base: Item?
}

struct NoteDraft: Equatable {
    var name: String
    var title: String
    var body: String
    var base: Note
}

enum Prompt {
    case statusNote(id: String, status: ItemStatus)
    case newItem(parent: String)
    case moveTo(id: String)
    case hold(id: String)
    case answer(id: String)
    case discuss(id: String)
    case problem(id: String)
    case newProject
    /// The address of a plan that another machine holds.
    case remotePlan
}

struct ChangeScope: OptionSet {
    let rawValue: Int
    static let root = ChangeScope(rawValue: 1 << 0)
    static let sidebar = ChangeScope(rawValue: 1 << 1)
    static let content = ChangeScope(rawValue: 1 << 2)
    static let detail = ChangeScope(rawValue: 1 << 3)
    static let bars = ChangeScope(rawValue: 1 << 4)
    static let palette = ChangeScope(rawValue: 1 << 5)
    static let topbar = ChangeScope(rawValue: 1 << 6)
    static let allPlan: ChangeScope = [.sidebar, .content, .detail, .bars, .topbar]
}

struct LaunchOptions {
    var storeFlag: String?
    var selectID: String?
    var ready = false
    var needsYou = false
    var inProgress = false
    var noteName: String?
    var palette = false
    var sidebarHidden = false
    var liveFile: URL?
    var shotPath: String?
    var shotWidth: Int32 = 1280
    var shotHeight: Int32 = 800

    static func parse(_ args: [String] = ProcessInfo.processInfo.arguments) -> LaunchOptions {
        var opt = LaunchOptions()
        func arg(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
        }
        opt.storeFlag = arg("--store")
        opt.selectID = arg("--select")
        opt.ready = args.contains("--ready")
        opt.needsYou = args.contains("--needs-you")
        opt.inProgress = args.contains("--in-progress")
        opt.noteName = arg("--note")
        opt.palette = args.contains("--palette")
        opt.sidebarHidden = args.contains("--sidebar-hidden")
        if let lf = arg("--live-file") { opt.liveFile = URL(fileURLWithPath: lf) }
        opt.shotPath = arg("--shot")
        if let sz = arg("--shot-size") {
            let parts = sz.lowercased().split(separator: "x")
            if parts.count == 2, let w = Int32(parts[0]), let h = Int32(parts[1]), w >= 640, h >= 400 {
                opt.shotWidth = w
                opt.shotHeight = h
            }
        }
        return opt
    }
}

private struct UIStateFile: Codable {
    var notesOpen: Bool = false
}

final class LinuxModel {
    let config = BockaConfig.standard()
    let launch: LaunchOptions
    var isShotMode: Bool { launch.shotPath != nil }

    private(set) var storeURL: URL?
    /// The lists worked out from the plan that is about to be set, when they came with it from a read
    /// off this thread: working them out looks at every item, and must not be done here for a plan
    /// that was read elsewhere. Taken once, as the plan is set.
    private var listsWithTheRead: PlanLists?
    private var mutator: Mutator? {
        didSet {
            let lists = listsWithTheRead ?? PlanLists(store)
            listsWithTheRead = nil
            ready = lists.ready
            requests = lists.requests.filter { !($0.kind == .decision && $0.item.ownerDiscuss != nil) }
            decisions = lists.decisions
            claims = lists.claims
            if let id = selectedItem, store.item(id) == nil {
                selectedItem = nil
            }
            if case .note(let name)? = sidebar, !store.notes.contains(where: { $0.name == name }) {
                sidebar = store.projects.first.map { .project($0.id) }
            }
        }
    }

    private(set) var ready = ReadyList()
    private(set) var requests: [OwnerRequest] = []
    private(set) var decisions: [DecisionGroup] = []
    private(set) var claims: [Item] = []
    private(set) var log: [LogEntry] = []
    private(set) var overview = Overview()
    private(set) var lastLook: String?

    static let overviewLookSeconds: TimeInterval = 5
    var clock: () -> Date = { Date() }
    private(set) var overviewUpSince: Date?
    var overviewSeen = false

    private(set) var history = EditHistory()
    var sidebar: SidebarEntry? {
        didSet {
            if let project = outlineProject, let id = selectedItem, store.item(id)?.project != project {
                selectedItem = nil
            }
            if case .note(let name)? = sidebar {
                if noteDraft?.name != name { noteDraft = nil }
            } else {
                noteDraft = nil
            }
        }
    }
    var selectedItem: String? {
        didSet {
            if selectedItem != oldValue {
                wantedFields = []
                notice = nil
            }
            noteOverview()
        }
    }
    var wantedFields: Set<DetailField> = []
    var expanded: Set<String> = []
    var query = ""
    var scrollTarget: String?
    var sidebarVisible = true
    var paletteOpen = false
    var paletteQuery = "" { didSet { paletteIndex = 0 } }
    var paletteIndex = 0
    var notice: String?
    var message: String?
    var dragging: String?
    var notesOpen = false

    private var forms: [String: DraftForm] = [:]
    var noteDraft: NoteDraft?

    var editorOpen: Bool {
        if let id = selectedItem, forms[id]?.draft != nil { return true }
        if noteDraft != nil { return true }
        return false
    }

    // Callbacks wired by PlanPart
    var onChange: ((ChangeScope) -> Void)?
    var onOpenPrompt: ((Prompt) -> Void)?
    var onOpenImport: (() -> Void)?
    var onFocusSearch: (() -> Void)?
    var onCopyClipboard: ((String) -> Void)?
    var onConfirmUnsaved: ((UnsavedQuestion, @escaping () -> Void) -> Void)?

    private var watcher: OpaquePointer?
    private var liveTimerID: UInt32 = 0
    /// The plan is on another machine: the window draws from this machine's copy of it, and every
    /// change is made by the plan's host. Nil for a plan folder on this machine.
    private(set) var session: RemoteSession?
    private var sessionTimerID: UInt32 = 0
    /// Why nothing can be changed just now, while the plan's host does not answer; nil when it does.
    private(set) var hostAwayLine: String?
    /// What the window is waiting on the host for, while it waits: a change on its way, or the plan being fetched.
    private(set) var busyLine: String?
    /// A change is on its way to the host. The window still draws then, so a second change is refused until the first is back.
    private var sending = false
    /// A change was asked for while another was on its way, and refused: the line at the foot says so until the wait is over.
    private var refusedWhileSending = false
    private var sendingSeconds = 0
    private var lastFetchLine = Date.distantPast
    /// A plan on another machine is being fetched for the first time: how far it has come. The welcome
    /// page shows this in place of its choices, since a plan is on its way.
    private(set) var fetchLine: String?
    /// The last change got no answer from the host: what it left at the foot goes when the host has answered again.
    private var changeGotNoAnswer = false
    var liveFile = LivePane.standardFile
    private(set) var livePanes: [LivePane]?
    private(set) var claimPlaces: [String: (claimant: String, place: ClaimPlace?)] = [:]

    // The transport for the push of the owner's changes
    var pushTransport: PushTransport?
    var pushDelay: Double = 5
    lazy var pushCoordinator: (URL) -> String? = { [config] in config.coordinator(at: $0) }
    lazy var pushMachine: () -> String? = { [config] in config.machine }
    private(set) var pushPending: [LogEntry] = []
    private var pushPlan: URL?
    private var pushDue: DispatchWorkItem?

    var store: Store { mutator?.store ?? Store() }
    var hasStore: Bool { mutator != nil }
    /// Reads the plan off this thread, which is the window's and, in another app's window, that app's:
    /// reading a plan takes as long as the plan is large. Every read asked for and every change made
    /// from here has a number there, and a read's result is used only while its number is the newest.
    let reader = PlanReader()
    /// How many reads of the plan this window has taken, and how many changes it has made itself: for
    /// a test that waits for the window to have taken one (`WindowState`).
    private(set) var readsTaken = 0
    private(set) var ownChanges = 0
    private var testState: WindowState?
    /// A copy of a plan on another machine carries READONLY for everything else that opens it; this
    /// window's changes go to the host, so it can be edited for as long as the host answers.
    var isEditable: Bool {
        guard mutator != nil else { return false }
        if session != nil { return hostAwayLine == nil }
        return !store.isReadOnly && store.readOnlyReason == nil
    }
    /// The line under the bars that says why the plan cannot be changed.
    var planBanner: String? { session != nil ? hostAwayLine : store.readOnlyReason }
    var recent: [URL] { config.recent.filter { $0 != storeURL && FileManager.default.fileExists(atPath: $0.path) } }

    init(launch: LaunchOptions = LaunchOptions.parse()) {
        self.launch = launch
        self.pushTransport = launch.shotPath != nil ? nil : DojoSend.standard()
        self.notesOpen = loadUIState().notesOpen
        if launch.sidebarHidden { sidebarVisible = false }

        // `--store`, then BOCKA_STORE, then the config file, as the command reads them: the first that is
        // set. An ssh:// place there is a plan on another machine.
        let environment = ProcessInfo.processInfo.environment
        let named = launch.storeFlag ?? environment["BOCKA_STORE"].flatMap { $0.isEmpty ? nil : $0 }
        if let named, RemotePlan.isRemote(named) {
            do { openRemote(try RemotePlan(named)) } catch { message = "\(error)" }
        } else if named == nil, let plan = config.remote {
            openRemote(plan)
        } else if let found = StoreLocation.resolve(flag: launch.storeFlag, environment: environment, config: config) {
            openInternal(found.url, remember: false, launchView: true)
        }
        applyLaunchView()
        testState = WindowState(model: self)
        if launch.palette { openPalette() }
        if let lf = launch.liveFile {
            liveFile = lf
            refreshLive()
        }
    }

    /// Opens the plan at an ssh:// address and remembers the choice, as `bocka use` does.
    func chooseRemote(_ text: String) {
        let plan: RemotePlan
        do {
            plan = try RemotePlan(text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            message = "\(error)"
            notify([.bars, .root])
            return
        }
        guardUnsaved { [weak self] in
            guard let self else { return }
            if !self.isShotMode { try? self.config.setRemote(plan) }
            self.message = nil
            self.openRemote(plan)
        }
    }

    /// What the launch asked to be shown: an item, a view, a note. Applied once a plan is open, which
    /// for a plan on another machine can be after the window is up.
    private func applyLaunchView() {
        guard hasStore else { return }
        if let id = launch.selectID { jump(to: id) }
        if launch.ready { sidebar = .ready }
        if launch.needsYou { sidebar = .needsYou }
        if launch.inProgress { sidebar = .inProgress }
        if let noteName = launch.noteName { sidebar = .note(noteName) }
    }

    deinit {
        stopWatcher()
        if liveTimerID != 0 { bocka_source_remove(liveTimerID) }
        if sessionTimerID != 0 { bocka_source_remove(sessionTimerID) }
    }

    private func uiStateURL() -> URL {
        config.dir.appendingPathComponent("ui-state.json")
    }

    private func loadUIState() -> UIStateFile {
        guard let data = FileManager.default.contents(atPath: uiStateURL().path),
              let state = try? JSONDecoder().decode(UIStateFile.self, from: data) else {
            return UIStateFile()
        }
        return state
    }

    func toggleNotesOpen() {
        notesOpen.toggle()
        if !isShotMode {
            let state = UIStateFile(notesOpen: notesOpen)
            if let data = try? JSONEncoder().encode(state) {
                try? FileManager.default.createDirectory(at: config.dir, withIntermediateDirectories: true)
                try? data.write(to: uiStateURL(), options: .atomic)
            }
        }
        notify(.sidebar)
    }

    func notify(_ scope: ChangeScope) {
        onChange?(scope)
    }

    // MARK: - Store opening & creation

    private func stopWatcher() {
        if let w = watcher {
            bocka_watcher_free(w)
            watcher = nil
        }
    }

    /// Opens a store, guarding unsaved edits asynchronously if needed.
    func open(_ url: URL, remember: Bool) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            message = "The plan folder is not there: \(url.path). If it is in a synced folder, check that the sync client is running."
            notify([.bars, .root])
            return
        }
        guard StoreFolder.isStore(url) else {
            message = "\(url.path) is not a plan folder."
            notify([.bars, .root])
            return
        }
        guardUnsaved { [weak self] in
            self?.openInternal(url, remember: remember)
        }
    }

    /// Opens a plan that another machine holds: this machine's copy of it, brought up to the host
    /// first. With the host away the copy opens as it was filled last, and says so; with no copy
    /// yet there is nothing to show but the reason.
    func openRemote(_ plan: RemotePlan) {
        let session = RemoteSession(plan: plan)
        // A picture with no person is drawn once and has no loop to hear an answer on: it waits for the fill.
        if isShotMode {
            var away: String?
            do {
                try session.fill()
            } catch {
                guard session.copy.state != nil else {
                    message = "\(error)"
                    notify([.bars, .root])
                    return
                }
                away = session.lineWhenAway
            }
            openInternal(session.copy.dir, remember: false, session: session, away: away)
            return
        }
        // The window is up while the plan is fetched, and says how far the fetch has come. With a copy
        // from before, that copy shows meanwhile; the first time there is only the line.
        let hadCopy = session.copy.state != nil
        let window = WeakModel(self)
        let bring = {
            session.bring(progress: { state in Gtk.idle { window.model?.fetching(session, state, hadCopy: hadCopy) } },
                          done: { error in Gtk.idle { window.model?.fetched(session, error, hadCopy: hadCopy) } })
        }
        if hadCopy {
            // The copy first, then the fetch: the fetch's end is told to the window that has this
            // session's plan open, and the copy is read off this thread, so it is open a moment later.
            openInternal(session.copy.dir, remember: false, session: session, away: nil, launchView: true) { [weak self] in
                guard let self, self.session === session else { return }
                self.busyLine = session.lineWhileFetching(nil)
                self.notify(.bars)
                bring()
            }
        } else {
            message = nil
            fetchLine = session.lineWhileFetching(nil)
            notify([.bars, .root])
            bring()
        }
    }

    /// The fetch has come this far. Said at most three times a second: the first time the whole window is drawn for it.
    fileprivate func fetching(_ session: RemoteSession, _ state: PlanCopy.Progress, hadCopy: Bool) {
        guard hadCopy ? self.session === session : !hasStore else { return }
        guard state.filesDone == state.files || Date().timeIntervalSince(lastFetchLine) >= 0.3 else { return }
        lastFetchLine = Date()
        let line = session.lineWhileFetching(state)
        if hadCopy {
            busyLine = line
            notify(.bars)
        } else {
            fetchLine = line
            notify([.bars, .root])
        }
    }

    /// The fetch is over: the plan as the host has it, or the reason it could not be fetched.
    fileprivate func fetched(_ session: RemoteSession, _ error: Error?, hadCopy: Bool) {
        if hadCopy {
            guard self.session === session else { return }
            busyLine = nil
            if error != nil {
                hostAwayLine = session.lineWhenAway
                notify([.root, .allPlan])
            } else {
                reloadFromDisk()
                notify(.bars)
            }
        } else if !hasStore {
            fetchLine = nil
            if let error {
                message = "\(error)"
                notify([.bars, .root])
            } else {
                message = nil
                openInternal(session.copy.dir, remember: false, session: session, away: nil, launchView: true)
            }
        }
    }

    /// What the regular question to the host came back with. Called on the main thread.
    fileprivate func took(_ outcome: RemoteSession.Outcome) {
        guard let session else { return }
        switch outcome {
        case .same:
            break
        case .filled:
            let wasAway = hostAwayLine != nil
            hostAwayLine = nil
            // What a change that got no answer left at the foot is out of date now: the plan is the host's again.
            if wasAway || changeGotNoAnswer { message = nil }
            changeGotNoAnswer = false
            reloadFromDisk()
            if wasAway { notify([.root, .allPlan]) }
        case .away:
            // A change that got no answer stays said for as long as the host is away.
            let line = changeGotNoAnswer ? session.lineWhenAChangeGotNoAnswer : session.lineWhenAway
            if hostAwayLine != line {
                hostAwayLine = line
                notify([.root, .allPlan])
            }
        }
    }

    private func watchHost() {
        if sessionTimerID != 0 {
            bocka_source_remove(sessionTimerID)
            sessionTimerID = 0
        }
        guard session != nil, !isShotMode else { return }
        // Every five seconds, as Dojo's list of panes is read. The question is asked off this thread;
        // its answer comes back to it through the main loop.
        let window = WeakModel(self)
        sessionTimerID = Gtk.timeout(ms: 5000) {
            window.model?.session?.poll { outcome in
                Gtk.idle { window.model?.took(outcome) }
            }
            return true
        }
    }

    /// Opens the plan in `url`: asks for it to be read, off this thread, and shows it when it is here.
    /// Meanwhile the window says that it reads, on its first page when it shows no plan yet and at
    /// its foot when it shows another. `launchView` is for a plan opened as the window starts: what the
    /// launch asked to be shown is applied once the plan is open. `then` runs after that, on this thread.
    /// A picture with no person is drawn once and has no loop to hear an answer on: it reads here.
    private func openInternal(_ url: URL, remember: Bool, session: RemoteSession? = nil, away: String? = nil,
                              launchView: Bool = false, then: (() -> Void)? = nil) {
        let since = config.lastLook(at: url)
        if isShotMode {
            finishOpen(url, Result { try PlanRead.now(url, since: since) }, remember: remember, session: session, away: away,
                       launchView: launchView)
            then?()
            return
        }
        let line = "Reading the plan in \(url.lastPathComponent)."
        if hasStore { busyLine = line } else { fetchLine = line }
        notify(hasStore ? .bars : [.bars, .root])
        let window = WeakModel(self)
        reader.read(url, since: since) { number, result in
            Gtk.idle {
                // Overtaken while it was on its way here: another plan was asked for, or this one changed.
                guard let model = window.model, model.reader.isNewest(number) else { return }
                // An edit begun while the plan was read is asked about, as before any open.
                model.guardUnsaved {
                    guard let model = window.model, model.reader.isNewest(number) else { return }
                    model.finishOpen(url, result, remember: remember, session: session, away: away, launchView: launchView)
                    then?()
                }
            }
        }
    }

    private func finishOpen(_ url: URL, _ result: Result<PlanRead, Error>, remember: Bool, session: RemoteSession?, away: String?,
                            launchView: Bool) {
        fetchLine = nil
        busyLine = nil
        do {
            let read = try result.get()
            readsTaken += 1
            var opened = Mutator(dir: url, store: read.store, actor: Actor.app)
            opened.host = session
            if remember, !isShotMode { try config.setStore(url) }
            rememberLookOnLeaving()
            stopWatcher()
            self.session = session
            hostAwayLine = away
            busyLine = nil
            sending = false
            // While a change is on its way the window goes on drawing, and counts the seconds once the host is slow.
            let window = WeakModel(self)
            session?.whileWaiting = { answered in
                let started = Date()
                var shown = 0
                while !answered() {
                    Gtk.runPending()
                    usleep(20_000)
                    let seconds = Int(Date().timeIntervalSince(started))
                    if seconds != shown, seconds >= 2, let model = window.model, let session = model.session {
                        shown = seconds
                        model.sendingSeconds = seconds
                        model.busyLine = session.lineWhileSending(seconds: seconds, refused: model.refusedWhileSending)
                        model.notify(.bars)
                    }
                }
            }
            listsWithTheRead = read.lists
            mutator = opened
            storeURL = url
            lastLook = config.lastLook(at: url)
            overviewSeen = false
            overviewUpSince = nil
            history = EditHistory()
            forms = [:]
            noteDraft = nil
            selectedItem = nil
            expanded = []
            query = ""
            message = nil
            notice = nil
            sidebar = opened.store.projects.first.map { .project($0.id) }
            // A copy changes only when this window fills it, and the window reads it again then.
            if !isShotMode, session == nil {
                watcher = Gtk.watch(path: url.path) { [weak self] in
                    self?.reloadFromDisk()
                }
            }
            watchHost()
            log = read.log
            claimPlaces = read.places
            overview = read.overview
            watchLive()
            if launchView { applyLaunchView() }
            notify([.root, .allPlan])
        } catch {
            message = "\(error)"
            notify([.bars, .root])
        }
    }

    func createPlan(at url: URL) {
        guardUnsaved { [weak self] in
            guard let self else { return }
            do {
                try StoreFolder.create(at: url)
                self.openInternal(url, remember: true)
            } catch {
                self.message = "\(error)"
                self.notify([.bars, .root])
            }
        }
    }

    // MARK: - Unsaved edits guard

    func form(for id: String) -> DraftForm {
        if let f = forms[id] { return f }
        let f = DraftForm()
        forms[id] = f
        return f
    }

    func hasDraft(_ id: String) -> Bool {
        forms[id]?.draft != nil
    }

    private var unsavedIDs: [String] {
        let open = Set(forms.filter { $0.value.draft != nil }.keys)
        let order = store.planOrder().map(\.id).filter(open.contains)
        return order + open.subtracting(order).sorted()
    }

    var unsavedQuestion: UnsavedQuestion? {
        var ids = unsavedIDs
        if let nd = noteDraft { ids.append("note:\(nd.name)") }
        guard !ids.isEmpty else { return nil }
        var lines = ids.prefix(5).map { id -> String in
            if id.hasPrefix("note:") {
                let name = String(id.dropFirst(5))
                return "Note: \(store.notes.first(where: { $0.name == name })?.title ?? name)"
            }
            return store.item(id).map { "\(id) \($0.title)" } ?? id
        }
        if ids.count > 5 { lines.append("and \(ids.count - 5) more") }
        return UnsavedQuestion(ids: ids, text: lines.joined(separator: "\n"))
    }

    func discardAllDrafts() {
        for f in forms.values { f.draft = nil }
        forms = [:]
        noteDraft = nil
    }

    func reviewFirstUnsaved() {
        guard let first = unsavedQuestion?.ids.first else { return }
        if first.hasPrefix("note:") {
            sidebar = .note(String(first.dropFirst(5)))
            notify([.sidebar, .content, .detail])
        } else {
            jump(to: first)
        }
    }

    func guardUnsaved(_ proceed: @escaping () -> Void) {
        guard let q = unsavedQuestion else {
            proceed()
            return
        }
        if let confirm = onConfirmUnsaved {
            confirm(q) { [weak self] in
                self?.discardAllDrafts()
                proceed()
            }
        } else {
            proceed()
        }
    }

    // MARK: - Computed views

    var selectedNote: Note? {
        guard case .note(let name)? = sidebar else { return nil }
        return store.notes.first { $0.name == name }
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    var outlineProject: String? {
        switch sidebar {
        case .project(let p)?, .completed(let p)?: return p
        default: return nil
        }
    }

    var inCompleted: Bool {
        if case .completed? = sidebar { return true }
        return false
    }

    func outlineChildren(of parent: String) -> [Item] {
        inCompleted ? store.completedChildren(of: parent) : store.outlineChildren(of: parent, showClosed: false)
    }

    var rows: [OutlineRow] {
        let s = store
        if isSearching {
            return s.search(query).map { OutlineRow(item: $0, depth: 0, hasChildren: false) }
        }
        guard let project = outlineProject else { return [] }
        var out: [OutlineRow] = []
        func walk(_ parent: String, depth: Int) {
            for item in outlineChildren(of: parent) {
                let hasKids = !outlineChildren(of: item.id).isEmpty
                out.append(OutlineRow(item: item, depth: depth, hasChildren: hasKids))
                if hasKids, expanded.contains(item.id) { walk(item.id, depth: depth + 1) }
            }
        }
        walk(project, depth: 0)
        return out
    }

    var conflictBanner: String? {
        let copies = store.conflictCopies
        guard !copies.isEmpty else { return nil }
        let names = copies.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let count = copies.count == 1 ? "1 sync conflict copy" : "\(copies.count) sync conflict copies"
        let logOnly = copies.allSatisfy {
            $0.hasPrefix("\(ChangeLog.folder)/") && ChangeLog.monthOfCopy(($0 as NSString).lastPathComponent) != nil
        }
        if logOnly {
            return "\(count) of the change log: \(names). The next change folds it back in; merge by hand only if it is still here after one."
        }
        return "\(count): \(names). Two machines changed the same item; merge them by hand."
    }

    var firstConflictURL: URL? {
        store.conflictCopies.first.flatMap { storeURL?.appendingPathComponent($0) }
    }

    func opensMenu(_ item: Item) -> Bool { item.statusNote != nil }

    func prefill(_ prompt: Prompt) -> String {
        guard case .statusNote(let id, let status) = prompt, let item = store.item(id), item.status == status else { return "" }
        return item.statusNote ?? ""
    }

    func counterText(_ id: String) -> String? {
        guard let below = store.below(id) else { return nil }
        return inCompleted ? "\(below.total - below.open)" : below.label(showClosed: false)
    }

    func counterHelp(_ id: String) -> String? {
        guard let below = store.below(id) else { return nil }
        return inCompleted ? "\(below.total - below.open) closed of \(below.total) below this one" : below.help
    }

    var sidebarNotes: [Note] {
        notesOpen ? store.notes : store.notes.filter { sidebar == .note($0.name) }
    }

    var footerName: String { store.name }

    var footerPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if let session { return session.plan.text }
        return (storeURL?.path ?? "").replacingOccurrences(of: home, with: "~")
    }

    func pictureURL(_ line: Pictures.Line) -> URL? {
        guard let dir = storeURL, let path = store.picturePath(line) else { return nil }
        return dir.appendingPathComponent(path)
    }

    var selectionIsOutsideItsList: Bool {
        guard let id = selectedItem, let home = homeList(of: id) else { return false }
        return sidebar != home || isSearching
    }

    func homeList(of id: String) -> SidebarEntry? {
        guard let item = store.item(id) else { return nil }
        let inList = store.subtree(of: id).contains { $0.status.isOpen }
        return inList ? .project(item.project) : .completed(item.project)
    }

    var newItemParent: String? {
        if let selected = selectedItem, store.item(selected) != nil { return selected }
        if case .project(let project)? = sidebar { return project }
        return nil
    }

    // MARK: - Navigation & actions

    func selectSidebar(_ entry: SidebarEntry) {
        sidebar = entry
        notify([.sidebar, .content, .detail, .topbar])
    }

    func toggle(_ id: String) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        notify(.content)
    }

    @discardableResult
    func showOverview() -> Bool {
        guard selectedItem != nil else { return false }
        selectedItem = nil
        notify([.content, .detail, .topbar, .bars])
        return true
    }

    func openInPlace(_ id: String) {
        guard store.item(id) != nil else { return }
        selectedItem = id
        notify([.content, .detail, .topbar, .bars])
    }

    func showInList() {
        if let id = selectedItem { jump(to: id) }
    }

    func jump(to id: String) {
        guard let home = homeList(of: id) else { return }
        query = ""
        sidebar = home
        expanded.formUnion(store.ancestors(of: id))
        selectedItem = id
        scrollTarget = id
        notify([.sidebar, .content, .detail, .topbar, .bars])
    }

    func setQuery(_ next: String) {
        guard next != query else { return }
        query = next
        notify([.content, .detail])
    }

    func focusSearch() { onFocusSearch?() }

    // MARK: - Command palette

    func openPalette() {
        guard hasStore else { return }
        paletteQuery = ""
        paletteIndex = 0
        paletteOpen = true
        notify(.palette)
    }

    func closePalette() {
        guard paletteOpen else { return }
        paletteOpen = false
        notify(.palette)
    }

    var paletteEntries: [PaletteEntry] {
        Palette.results(paletteQuery, actions: paletteActions.map(\.entry), store: store)
    }

    func movePalette(by step: Int) {
        let count = paletteEntries.count
        guard count > 0 else { return }
        paletteIndex = (paletteIndex + step + count) % count
        notify(.palette)
    }

    func runPalette(_ entry: PaletteEntry? = nil) {
        let entries = paletteEntries
        guard let chosen = entry ?? (entries.indices.contains(paletteIndex) ? entries[paletteIndex] : nil) else { return }
        paletteOpen = false
        notify(.palette)
        switch chosen.target {
        case .action(let name): paletteActions.first { $0.entry.target == .action(name) }?.run()
        case .item(let id): jump(to: id)
        case .note(let name): selectSidebar(.note(name))
        }
    }

    private var paletteActions: [(entry: PaletteEntry, run: () -> Void)] {
        func action(_ name: String, _ title: String, key: String? = nil, _ run: @escaping () -> Void) -> (PaletteEntry, () -> Void) {
            (PaletteEntry(target: .action(name), title: title, key: key), run)
        }
        var list = [
            action("ready", "Go to Ready", key: "Ctrl+1") { [weak self] in self?.selectSidebar(.ready) },
            action("inProgress", "Go to In progress", key: "Ctrl+2") { [weak self] in self?.selectSidebar(.inProgress) },
            action("needsYou", "Go to Needs you", key: "Ctrl+3") { [weak self] in self?.selectSidebar(.needsYou) },
            action("search", "Search", key: "Ctrl+F") { [weak self] in self?.focusSearch() },
            action("reload", "Reload from disk", key: "Ctrl+R") { [weak self] in self?.reloadFromDisk() },
            action("markSeen", "Mark changes as seen") { [weak self] in self?.markSeen() },
        ]
        if isEditable {
            if let parent = newItemParent {
                list.append(action("newItem", "New item", key: "Ctrl+N") { [weak self] in self?.onOpenPrompt?(.newItem(parent: parent)) })
            }
            list.append(action("newProject", "New project") { [weak self] in self?.onOpenPrompt?(.newProject) })
        }
        guard let id = selectedItem, let item = store.item(id) else { return list }
        list.append(action("copyID", "Copy ID \(id)", key: "Ctrl+C") { [weak self] in self?.copyID(id) })
        guard isEditable, item.kind != .project else { return list }
        list.append(action("edit", "Edit \(id)") { [weak self] in self?.openItemEditor(id) })
        for status in ItemStatus.allCases where status != item.status {
            let title = status.requiresNote ? "Set status: \(status.rawValue)..." : "Set status: \(status.rawValue)"
            list.append(action("status-\(status.rawValue)", title, key: status.key.uppercased()) { [weak self] in self?.choose(status, for: item) })
        }
        list.append(action("hold", "Put on hold...") { [weak self] in self?.onOpenPrompt?(.hold(id: id)) })
        list.append(action("move", "Move to...", key: "Ctrl+Shift+M") { [weak self] in self?.onOpenPrompt?(.moveTo(id: id)) })
        if item.claimedBy != nil {
            list.append(action("release", "Release claim") { [weak self] in self?.release(id) })
        } else if store.readiness(of: item).isReady {
            list.append(action("claim", "Claim") { [weak self] in self?.claim(id) })
        }
        return list
    }

    // MARK: - Item & Note editing

    /// The item whose editor was just asked for (or the note, as "note:" and its name), until its
    /// editor is built: that editor's title field takes the keys. Said here, and not left to where the toolkit moves the keys when the button
    /// that was clicked goes away: in the plan's own window that happened to be the title field, and
    /// as a part of another app's window it was nothing, so what was typed went nowhere.
    var editorToGiveTheKeys: String?

    func openItemEditor(_ id: String) {
        guard isEditable, let item = store.item(id), item.kind != .project else { return }
        editorToGiveTheKeys = id
        let f = form(for: id)
        if f.draft == nil {
            f.base = item
            f.draft = Draft(title: item.title, size: item.size ?? "", body: item.body,
                            runsOn: item.runsOn.joined(separator: ", "), repos: item.repos.joined(separator: ", "))
        }
        notify([.detail, .content])
    }

    func cancelItemEditor(_ id: String) {
        forms[id]?.draft = nil
        notify([.detail, .content])
    }

    @discardableResult
    func saveItemEditor(_ id: String) -> Bool {
        guard let f = forms[id], let draft = f.draft else { return false }
        guard store.item(id) == f.base else {
            message = "\(id) changed on disk while you were editing. Nothing was written: copy your text, Cancel and edit again."
            notify(.bars)
            return false
        }
        func words(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let size = draft.size.trimmingCharacters(in: .whitespaces)
        let edit = ItemEdit(title: draft.title, size: .some(size.isEmpty ? nil : size), body: draft.body,
                            runsOn: words(draft.runsOn), repos: words(draft.repos))
        if perform({ try $0.edit(id, edit) }) != nil {
            f.draft = nil
            notify([.detail, .content])
            return true
        }
        return false
    }

    func openNoteEditor(_ note: Note) {
        guard isEditable else { return }
        editorToGiveTheKeys = "note:" + note.name
        noteDraft = NoteDraft(name: note.name, title: note.title, body: note.body, base: note)
        notify(.content)
    }

    func cancelNoteEditor() {
        noteDraft = nil
        notify(.content)
    }

    @discardableResult
    func saveNote(_ name: String, title: String, body: String, base: Note) -> Bool {
        guard store.notes.first(where: { $0.name == name }) == base else {
            message = "The note changed on disk while you were editing. Nothing was written: copy your text, Cancel and edit again."
            notify(.bars)
            return false
        }
        if perform({ try $0.editNote(name, NoteEdit(title: title, body: body)) }) != nil {
            noteDraft = nil
            notify([.sidebar, .content])
            return true
        }
        return false
    }

    func retireNote(_ name: String) {
        guard perform({ try $0.retireNote(name) }) != nil else { return }
        if sidebar == .note(name) { sidebar = nil }
        notify([.sidebar, .content])
    }

    // MARK: - Plain keys

    func statusKey(_ key: String) -> Bool {
        guard isEditable, !paletteOpen, !editorOpen, let id = selectedItem, let item = store.item(id),
              let status = ItemStatus.forKey(key) else { return false }
        guard item.status != status else { return true }
        if status.requiresNote {
            choose(status, for: item)
        } else if perform({ try $0.setStatus(id, status) }) != nil {
            notice = "\(id) set to \(status.rawValue). Ctrl+Z undoes."
            notify(.bars)
        }
        return true
    }

    func escapeKey() -> Bool {
        guard !paletteOpen, !editorOpen else { return false }
        return showOverview()
    }

    // MARK: - Store mutations

    private struct StoreSnapshot: Equatable {
        var name: String
        var items: [Item]
        var notes: [Note]
        var conflictCopies: [String]
        var loadErrors: [String]
        var isReadOnly: Bool
        var isTrial: Bool
        var pictureFolders: [String: [String]]
        var logFirst: LogEntry?
        var logCount: Int
    }

    private func snapshot() -> StoreSnapshot {
        let s = store
        return StoreSnapshot(
            name: s.name,
            items: s.items,
            notes: s.notes,
            conflictCopies: s.conflictCopies,
            loadErrors: s.loadErrors,
            isReadOnly: s.isReadOnly,
            isTrial: s.isTrial,
            pictureFolders: s.pictureFolders,
            logFirst: log.first,
            logCount: log.count
        )
    }

    /// A change to a plan on this machine is under way, on a thread of its own.
    private var writing = false
    /// Something else was asked for while that change was being written, and was not taken. Said at
    /// the foot when the change is done and kept there: the change itself is over in a moment, and a
    /// line that went with it would be gone before anyone had read it.
    private var refusedWhileWriting = false
    /// Undo and redo asked for while a change to a plan on this machine was being written: taken in
    /// order when it is done, and not refused. Each acts on the history as the one before left it, which
    /// is what a held key means, and neither has anything to do with its result afterwards. Everything
    /// else is refused: a control that toggles still shows the value from before the first change, and
    /// a second click taken in order would undo the first.
    private var stepsThatWait: [(inout EditHistory, inout Mutator) throws -> Void] = []
    /// The same, for the window's state file.
    var changeUnderWay: Bool { writing || sending }

    /// Runs `work` on a thread of its own and keeps this thread's loop turning until it is done: the
    /// window goes on drawing and taking keys, and so does the app around it when this is its part of
    /// another app's window. A change reads the whole plan under the plan's lock before it writes,
    /// and that takes as long as the plan is large.
    ///
    /// The work is an escaping closure, and the changes that come here are declared so. It was once
    /// taken as one that does not escape and lent to the thread for the length of this call: the
    /// thread could still be letting go of it when this call returned, and the language ends the
    /// program when it finds that. One change in five was the app's end.
    private func whileTheWindowGoesOn<T>(_ work: @escaping () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let box = WorkResult<T>()
        Thread.detachNewThread {
            box.value = work()
            done.signal()
        }
        // A few turns of the loop, then a look at the work again: the loop can have something waiting
        // without end, a timer every few milliseconds or a frame after a frame, and this must not turn
        // it for as long as that lasts.
        while done.wait(timeout: .now() + .milliseconds(2)) != .success { Gtk.runPending(turns: 50) }
        return box.value!
    }

    /// What a thread hands back to the one that waits for it.
    private final class WorkResult<T>: @unchecked Sendable {
        var value: T?
    }

    /// One change, with what the window shows beside the plan afterwards. A plan on this machine: on a
    /// thread of its own, the plan read and the lists worked out there. A plan on another machine: here,
    /// since its session keeps the window going while the host is asked. A picture: here, with no loop.
    private func change<T>(_ working: inout Mutator, _ work: @escaping (inout Mutator) throws -> T) -> (Result<T, Error>, PlanRead?) {
        guard session == nil, !isShotMode, let url = storeURL else {
            return (Result { try work(&working) }, nil)
        }
        writing = true
        defer { writing = false }
        let start = working
        let since = lastLook
        let (result, after, beside) = whileTheWindowGoesOn { () -> (Result<T, Error>, Mutator, PlanRead) in
            var local = start
            let result = Result { try work(&local) }
            return (result, local, PlanRead.beside(local.store, in: url, since: since))
        }
        working = after
        return (result, beside)
    }

    /// After a change: the first undo or redo that was asked for while it was written, if any. It takes
    /// the next one itself when it is done.
    private func takeAStepThatWaited() {
        guard !writing, !stepsThatWait.isEmpty else { return }
        // Another plan was opened meanwhile: what waited was meant for the one before.
        guard mutator != nil, session == nil else {
            stepsThatWait = []
            return
        }
        step(stepsThatWait.removeFirst())
    }

    /// After a change: if something else was asked for while it was written, the foot says that it was
    /// not taken, after whatever the change itself has to say.
    private func sayWhatWasNotTaken() {
        guard refusedWhileWriting || refusedWhileSending else { return }
        refusedWhileWriting = false
        refusedWhileSending = false
        let line = session.map { NotTaken.whileSent(to: $0.plan.host) } ?? NotTaken.whileWritten
        message = (message.map { $0 + " " } ?? "") + line
    }

    /// The window's plan after a change: set only if the window still shows the plan that changed (its
    /// loop went on meanwhile, and another plan may have been opened), and numbered, so that no read
    /// asked for before the change can land over it.
    private func show(_ working: Mutator, of plan: URL?, beside: PlanRead?, changed: Bool) -> Bool {
        guard storeURL == plan else { return false }
        listsWithTheRead = beside?.lists
        mutator = working
        if changed {
            reader.changed()
            ownChanges += 1
        }
        return true
    }

    @discardableResult
    func perform(_ operation: @escaping (inout Mutator) throws -> ChangeSet) -> ChangeSet? {
        notice = nil
        guard mayChangeNow() else { return nil }
        guard var working = mutator else { return nil }
        let plan = storeURL
        beginSending()
        defer { takeAStepThatWaited() }
        let (result, beside) = change(&working, operation)
        sending = false
        busyLine = nil
        let written = working.takeWritten()
        var succeeded = false
        if case .success = result { succeeded = true }
        guard show(working, of: plan, beside: beside, changed: succeeded || !written.isEmpty) else { return nil }
        gather(written)
        defer {
            // On a copy a refusal fills it too: the plan on the screen may be older than what the window now has.
            if succeeded || !written.isEmpty || session != nil {
                if let beside {
                    log = beside.log
                    claimPlaces = beside.places
                    overview = beside.overview
                } else {
                    refreshLog()
                }
                notify(.allPlan)
            } else {
                notify(.bars)
            }
        }
        switch result {
        case .success(let set):
            history.record(set)
            message = working.logFailure.map { "The change is made, but the log line was not written: \($0)" }
            sayWhatWasNotTaken()
            return set
        case .failure(let error):
            message = "\(error)"
            sayWhatWasNotTaken()
            // A change that did not reach the host: the window says so until the host answers again.
            hostDidNotTake(error)
            return nil
        }
    }

    /// Reads the plan again, off this thread, and shows it when it is here. Asked for whenever a file
    /// of the plan changed, so reads can follow each other closely: one that a newer has overtaken is
    /// dropped, and so is one that was asked for before a change made from this window.
    func reloadFromDisk() {
        guard let url = storeURL, mutator != nil else { return }
        if isShotMode {
            take(Result { try PlanRead.now(url, since: lastLook) })
            return
        }
        let window = WeakModel(self)
        reader.read(url, since: lastLook) { number, result in
            Gtk.idle {
                guard let model = window.model, model.reader.isNewest(number), model.storeURL == url else { return }
                model.take(result)
            }
        }
    }

    /// A read of the plan that is open, taken on this thread: nothing here reads a file.
    private func take(_ result: Result<PlanRead, Error>) {
        let before = snapshot()
        do {
            let read = try result.get()
            readsTaken += 1
            listsWithTheRead = read.lists
            mutator?.take(read.store)
            log = read.log
            claimPlaces = read.places
            overview = read.overview
            let after = snapshot()
            guard before != after else { return }
            var scope: ChangeScope = [.sidebar, .bars, .topbar]
            if noteDraft == nil { scope.insert(.content) }
            let editingSelectedItem = selectedItem.map { hasDraft($0) } ?? false
            if !editingSelectedItem { scope.insert(.detail) }
            notify(scope)
        } catch {
            message = "\(error)"
            notify(.bars)
        }
    }

    private func refreshLog() {
        log = storeURL.map { ChangeLog.read($0, limit: 500) } ?? []
        claimPlaces = storeURL.map(Live.places) ?? [:]
        let news = storeURL.map { ChangeLog.read($0, since: lastLook, limit: lastLook == nil ? 100 : nil) } ?? []
        overview = Overview(log: news, since: lastLook, store: store)
    }

    @discardableResult
    func saveDecision(_ id: String, question: String, labels: [String], whys: [String]) -> Bool {
        let options = zip(labels, whys)
            .filter { !$0.0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { OwnerOption($0.0, why: $0.1) }
        return perform { try $0.setOwnerDecision(id, question, options: options) } != nil
    }

    func markSeen() {
        let now = Mutator.utcTimestamp()
        lastLook = now
        rememberLook(now: now)
        refreshLog()
        notify(.detail)
    }

    private func noteOverview() {
        let up = hasStore && selectedItem == nil
        if up {
            if overviewUpSince == nil { overviewUpSince = clock() }
        } else {
            overviewSeen = overviewLooked
            overviewUpSince = nil
        }
    }

    private var overviewLooked: Bool {
        overviewSeen || overviewUpSince.map { clock().timeIntervalSince($0) >= LinuxModel.overviewLookSeconds } == true
    }

    func rememberLookOnLeaving() {
        if overviewLooked { rememberLook(now: Mutator.utcTimestamp()) }
    }

    func rememberLook(now: String) {
        guard let url = storeURL, !isShotMode else { return }
        do {
            try config.setLastLook(now, at: url)
        } catch {
            message = "The last look was not kept: \(error)"
        }
    }

    func history(of id: String) -> [LogEntry] {
        Array(log.filter { $0.ids.contains(id) }.prefix(6))
    }

    func undo() {
        notice = nil
        step { try $0.undo(with: &$1) }
    }

    func redo() {
        notice = nil
        step { try $0.redo(with: &$1) }
    }

    private func step(_ action: @escaping (inout EditHistory, inout Mutator) throws -> Void) {
        if session == nil, writing {
            stepsThatWait.append(action)
            return
        }
        guard mayChangeNow() else { return }
        guard var working = mutator else { return }
        let plan = storeURL
        beginSending()
        defer { takeAStepThatWaited() }
        // The history goes with the change to its thread and comes back with it: the window's loop
        // goes on meanwhile and reads the one it holds.
        let stepsBox = WorkResult<EditHistory>()
        stepsBox.value = history
        let (result, beside) = change(&working) { mutator in
            var steps = stepsBox.value!
            defer { stepsBox.value = steps }
            try action(&steps, &mutator)
        }
        let steps = stepsBox.value!
        sending = false
        busyLine = nil
        let written = working.takeWritten()
        var succeeded = false
        if case .success = result { succeeded = true }
        guard show(working, of: plan, beside: beside, changed: succeeded || !written.isEmpty) else { return }
        history = steps
        gather(written)
        switch result {
        case .success:
            message = nil
        case .failure(let error):
            message = "\(error)"
            hostDidNotTake(error)
        }
        sayWhatWasNotTaken()
        if succeeded || !written.isEmpty || session != nil {
            if let beside {
                log = beside.log
                claimPlaces = beside.places
                overview = beside.overview
            } else {
                refreshLog()
            }
            notify(.allPlan)
        } else {
            notify(.bars)
        }
    }

    /// Whether a change may go to the host now. Every change of the window comes through `perform` or
    /// `step`, so this is the one place that refuses it, whatever control asked: while another change
    /// is on its way (the window draws and takes clicks meanwhile, and a second click on a control that
    /// toggles would undo the first), and while the host is away, when the window has said nothing can
    /// be changed. A refusal is said at the foot at once, and nothing is kept to do later.
    private func mayChangeNow() -> Bool {
        guard let session else {
            // A plan on this machine: the same rule for the moment a change is being written.
            if writing {
                refusedWhileWriting = true
                return false
            }
            return true
        }
        if sending {
            refusedWhileSending = true
            busyLine = session.lineWhileSending(seconds: sendingSeconds, refused: true)
            notify(.bars)
            return false
        }
        if hostAwayLine != nil {
            message = session.lineWhenWritingIsOff
            notify(.bars)
            return false
        }
        return true
    }

    /// Said before the change goes: the line is on the screen for as long as the host takes.
    private func beginSending() {
        guard let session else { return }
        sending = true
        refusedWhileSending = false
        sendingSeconds = 0
        busyLine = session.lineWhileSending(seconds: 0)
        notify(.bars)
    }

    /// A change, an undo or a redo that the host did not do. If the host is away the window says so and
    /// stops offering changes; an answer that never came is not a refusal, the host may have done it.
    private func hostDidNotTake(_ error: Error) {
        guard let session, session.away != nil else { return }
        changeGotNoAnswer = !(error is MutationError)
        hostAwayLine = changeGotNoAnswer ? session.lineWhenAChangeGotNoAnswer : session.lineWhenAway
        notify([.root, .allPlan])
    }

    // MARK: - Live Dojo link and the push of the owner's changes

    func watchLive() {
        guard liveTimerID == 0, !isShotMode else { return }
        refreshLive()
        liveTimerID = Gtk.timeout(ms: 5000) { [weak self] in
            self?.refreshLive()
            return true
        }
    }

    func refreshLive() {
        let now = LivePane.read(liveFile)
        if now != livePanes {
            livePanes = now
            if sidebar == .inProgress { notify(.content) }
        }
    }

    func liveStatus(_ item: Item) -> LiveStatus? {
        LiveStatus.of(item, places: claimPlaces, panes: livePanes, machine: pushMachine(), now: clock(), claims: store.claims())
    }

    private func gather(_ entries: [LogEntry]) {
        let owner = entries.filter { $0.actor == Actor.app }
        guard let storeURL, pushTransport != nil, !owner.isEmpty else { return }
        if pushPlan != nil, pushPlan != storeURL { flushPush() }
        pushPlan = storeURL
        pushPending += owner
        guard pushDue == nil else { return }
        let due = DispatchWorkItem { [weak self] in self?.flushPush() }
        pushDue = due
        DispatchQueue.main.asyncAfter(deadline: .now() + pushDelay, execute: due)
    }

    @discardableResult
    func flushPush(waiting: Bool = false) -> [PushMessage] {
        pushDue?.cancel()
        pushDue = nil
        defer {
            pushPending = []
            pushPlan = nil
        }
        guard let plan = pushPlan, !pushPending.isEmpty, let transport = pushTransport, let machine = pushMachine() else { return [] }
        let now = plan == storeURL ? store : ((try? Store.load(plan)) ?? Store())
        let messages = Push.messages(pushPending, plan: plan, store: now, machine: machine,
                                     coordinator: pushCoordinator(plan))
        transport.send(messages)
        if waiting { (transport as? DojoSend)?.drain() }
        return messages
    }

    // MARK: - Item commands

    func toggleStatus(_ item: Item) {
        guard !opensMenu(item) else { return }
        perform { try $0.setStatus(item.id, item.status.isOpen ? .done : .open) }
    }

    func choose(_ status: ItemStatus, for item: Item) {
        if status.requiresNote {
            onOpenPrompt?(.statusNote(id: item.id, status: status))
        } else {
            perform { try $0.setStatus(item.id, status) }
        }
    }

    func answer(_ prompt: Prompt, with text: String, second: String = "") {
        switch prompt {
        case .remotePlan:
            chooseRemote(text)
        case .newProject:
            let letters = text.trimmingCharacters(in: .whitespaces)
            if perform({ try $0.createProject(letters, title: second) }) != nil { selectSidebar(.project(letters)) }
        case .statusNote(let id, let status):
            perform { try $0.setStatus(id, status, note: text) }
        case .newItem(let parent):
            if let id = perform({ try $0.create(parent: parent, title: text) })?.createdID { jump(to: id) }
        case .moveTo(let id):
            let target = text.trimmingCharacters(in: .whitespaces)
            if perform({ try $0.move(id, parent: target) }) != nil { jump(to: id) }
        case .hold(let id):
            perform { try $0.setHold(id, text) }
        case .answer(let id):
            perform { try $0.answerDecision(id, text) }
        case .discuss(let id):
            perform { try $0.discuss(id, comment: text) }
        case .problem(let id):
            perform { try $0.reportProblem(id, comment: text) }
        }
    }

    func moveSelected(by step: Int) {
        guard let id = selectedItem, let parent = store.item(id)?.parent else { return }
        let siblings = outlineChildren(of: parent)
        guard let index = siblings.firstIndex(where: { $0.id == id }), siblings.indices.contains(index + step) else { return }
        let neighbour = siblings[index + step].id
        perform { try $0.reorder(id, step < 0 ? .before(neighbour) : .after(neighbour)) }
        scrollTarget = id
        notify(.content)
    }

    func clearMarker(_ marker: String, on item: Item) {
        let rest = item.markers.filter { $0 != marker }
        perform { try $0.edit(item.id, ItemEdit(markers: rest)) }
    }

    func claim(_ id: String) { perform { try $0.claim(id, as: Actor.app) } }
    func release(_ id: String) { perform { try $0.release(id) } }

    func queuePlace(_ id: String) -> (place: Int, of: Int)? {
        let queue = store.priorityQueue()
        return queue.firstIndex { $0.id == id }.map { ($0 + 1, queue.count) }
    }

    func setQueued(_ id: String, _ queued: Bool) {
        perform { try $0.setPriority(id, queued ? .end : nil) }
    }

    func moveInQueue(_ id: String, up: Bool) {
        let queue = store.priorityQueue()
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let next = up ? index - 1 : index + 1
        guard queue.indices.contains(next) else { return }
        perform { try $0.setPriority(id, up ? .before(queue[next].id) : .after(queue[next].id)) }
    }

    func copyID(_ id: String) { onCopyClipboard?(id) }

    func drop(_ dragged: String, on target: String, zone: DropZone, payload: String?) {
        dragging = nil
        guard payload == dragged, let plan = DropPlan.plan(store, dragged: dragged, target: target, zone: zone) else { return }
        perform { try $0.move(dragged, parent: plan.parent, plan.position) }
        if zone == .into {
            expanded.insert(target)
            notify(.content)
        }
    }
}

/// The model, held weakly, for an answer that comes back from another thread to the main loop.
final class WeakModel: @unchecked Sendable {
    weak var model: LinuxModel?
    init(_ model: LinuxModel) { self.model = model }
}
