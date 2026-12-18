import AppKit
import BockaCore
import SwiftUI
import Foundation
import UniformTypeIdentifiers

enum SidebarEntry: Hashable {
    case ready
    case inProgress
    case needsYou
    case project(String)
    /// A project's completed mirror, every closed item in the project's own staircase
    case completed(String)
    case note(String)
}

struct OutlineRow: Identifiable, Equatable {
    let id: String
    let depth: Int
    let hasChildren: Bool
}

/// What to ask before unsaved edits are dropped.
struct UnsavedQuestion: Equatable {
    var ids: [String]
    var text: String
}

enum UnsavedAnswer {
    case review, discard, cancel
}

/// What the self-test asks of the open detail pane.
enum EditCommand: Equatable {
    case open
    case setTitle(String)
    case setSize(String)
    case setBody(String)
    case save
    case cancel
}

/// The one-line questions: a required note, a new item's title, where to move an item.
enum Prompt: Identifiable {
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

    var id: String {
        switch self {
        case .statusNote(let id, let status): return "note-\(id)-\(status.rawValue)"
        case .newItem(let parent): return "new-\(parent)"
        case .moveTo(let id): return "move-\(id)"
        case .hold(let id): return "hold-\(id)"
        case .answer(let id): return "answer-\(id)"
        case .discuss(let id): return "discuss-\(id)"
        case .problem(let id): return "problem-\(id)"
        case .newProject: return "new-project"
        case .remotePlan: return "remote-plan"
        }
    }
}

/// Holds what the window shows. The data lives in the mutation layer; every change goes through it
/// and the views read the store it leaves behind.
public final class AppModel: ObservableObject {
    let config = BockaConfig.standard()

    @Published private(set) var storeURL: URL?
    /// The lists worked out from the plan that is about to be set, when they came with it from a read
    /// off the main thread: working them out looks at every item, and must not be done here for a plan
    /// that was read elsewhere. Taken once, as the plan is set.
    private var listsWithTheRead: PlanLists?
    @Published private var mutator: Mutator? {
        didSet {
            let lists = listsWithTheRead ?? PlanLists(store)
            listsWithTheRead = nil
            sidebarLists = lists
            reviewedGroups = Self.projects(of: lists.ready.reviewed)
            unreviewedGroups = Self.projects(of: lists.ready.notReviewed)
            // What the owner has handed back to talk through is not something they still owe.
            requests = lists.requests.filter { !($0.kind == .decision && $0.item.ownerDiscuss != nil) }
            decisions = lists.decisions
            claims = lists.claims
            outline = lists.outline
            plansSet += 1
        }
    }
    /// What the outline lists under each parent, made with the lists.
    private(set) var outline = OutlineIndex()
    /// Counts the plans set, so that rows worked out for one are not taken for the next.
    private var plansSet = 0
    /// The outline's rows as last worked out, and what they were worked out for.
    private var rowsKept: (key: RowsKey, rows: [OutlineRow])?
    private struct RowsKey: Equatable {
        var plan: Int
        var project: String?
        var completed: Bool
        var expanded: Set<String>
        var query: String?
    }
    /// The two lists at the top of the sidebar, made once per change of the store.
    private(set) var sidebarLists = PlanLists()
    var ready: ReadyList { sidebarLists.ready }

    struct ReadyGroup: Identifiable {
        let project: String
        let entries: ArraySlice<ReadyEntry>
        var id: String { project }
    }
    private(set) var reviewedGroups: [ReadyGroup] = []
    private(set) var unreviewedGroups: [ReadyGroup] = []

    /// Entries are in project order. Keep the ranges with this read so a repaint does no grouping.
    private static func projects(of entries: [ReadyEntry]) -> [ReadyGroup] {
        var groups: [ReadyGroup] = []
        var start = entries.startIndex
        while start < entries.endIndex {
            let project = entries[start].item.project
            var end = start + 1
            while end < entries.endIndex && entries[end].item.project == project { end += 1 }
            groups.append(ReadyGroup(project: project, entries: entries[start..<end]))
            start = end
        }
        return groups
    }
    private(set) var requests: [OwnerRequest] = []
    private(set) var decisions: [DecisionGroup] = []
    private(set) var claims: [Item] = []
    /// The last entries of the change log, for the History section.
    @Published private(set) var log: [LogEntry] = []
    /// What the empty detail pane shows, from the last look on this machine.
    @Published private(set) var overview = Overview()
    /// Nil until the first look at this plan on this machine.
    private(set) var lastLook: String?
    /// How long the overview must stay up in one stretch to count as a look.
    static let overviewLookSeconds: TimeInterval = 5
    /// The time, from here so the self-test can move it.
    var clock: () -> Date = { Date() }
    /// Since when the overview has been up in this stretch, or nil.
    private(set) var overviewUpSince: Date?
    /// Whether a stretch since this plan was opened has already been long enough.
    var overviewSeen = false
    /// Set by the pane itself, for the self-test.
    var overviewDrawn = false
    @Published var importing = false
    @Published private(set) var history = EditHistory()
    @Published var sidebar: SidebarEntry? {
        didSet {
            // A selection left over from another project must not catch Cmd-N: an empty project gets
            // its first segment from here.
            if let project = outlineProject, let id = selectedItem, store.item(id)?.project != project {
                selectedItem = nil
            }
        }
    }
    @Published var selectedItem: String? {
        didSet {
            if selectedItem != oldValue {
                wantedFields = []
                notice = nil
            }
            noteOverview()
        }
    }
    /// Empty fields asked for on the open item. They go when another item is opened.
    @Published var wantedFields: Set<DetailField> = []
    @Published var expanded: Set<String> = []
    @Published var query = ""
    @Published var scrollTarget: String?
    /// Held here so the self-test and a picture can collapse the sidebar.
    @Published var columnVisibility: NavigationSplitViewVisibility = .all
    @Published var paletteOpen = false
    @Published var paletteQuery = "" {
        didSet { paletteIndex = 0 }
    }
    @Published var paletteIndex = 0
    /// The window the plan is in. Plain keys act there and nowhere else.
    weak var planWindow: NSWindow?
    /// The view that stands behind the plan's part of its window, for its place and size. In a window
    /// of Bocka's own that is all of the content; inside another app it is the part the plan is given.
    weak var planArea: NSView?
    /// What a single key just did, in the place refusals show. The next action clears it.
    @Published var notice: String?
    /// Set by the menu itself, for the self-test.
    var paletteDrawn = false
    /// Goes up to ask the search field for the keyboard.
    @Published var searchFocus = 0
    /// Remembered per machine. A run with no person leaves it alone.
    @Published var notesOpen = UserDefaults.standard.bool(forKey: AppModel.notesOpenKey) {
        didSet { if !Headless.isRequested { UserDefaults.standard.set(notesOpen, forKey: AppModel.notesOpenKey) } }
    }
    private static let notesOpenKey = "notesOpen"
    @Published var prompt: Prompt?
    /// The last refusal or stale write, in one line.
    @Published var message: String?
    @Published var dragging: String?
    @Published var dropTarget: (id: String, zone: DropZone)?
    @Published var editCommand: EditCommand?
    /// Whether the mark and name have appeared in the title bar.
    var titleItemShown = false
    /// Where the list's controls and the detail pane are, for the self-test.
    var listControlsFrame: CGRect?
    var detailPaneFrame: CGRect?
    /// How tall the last outline row drew, for the self-test.
    var rowHeight: CGFloat?
    var lastJumpDrawn: String?
    /// Whether the detail pane is showing the editor.
    var editorOpen = false

    private var watcher: StoreWatcher?
    /// The open edits, by item. They live here and not in the detail pane, which goes away when
    /// another item is selected, and the words typed must not go with it.
    private var forms: [String: DraftForm] = [:]

    var store: Store { mutator?.store ?? Store() }
    var hasStore: Bool { mutator != nil }
    /// A copy of a plan on another machine carries READONLY for everything else that opens it; this
    /// window's changes go to the host, so it can be edited for as long as the host answers.
    var isEditable: Bool {
        guard mutator != nil else { return false }
        if session != nil { return hostAwayLine == nil }
        return !store.isReadOnly && store.readOnlyReason == nil
    }
    /// The line that says why the plan cannot be changed.
    var planBanner: String? { session != nil ? hostAwayLine : store.readOnlyReason }
    /// The plan is on another machine: the window draws from this machine's copy of it, and every
    /// change is made by the plan's host. Nil for a plan folder on this machine.
    private(set) var session: RemoteSession?
    private var sessionTimer: Timer?
    /// Why nothing can be changed just now, while the plan's host does not answer; nil when it does.
    @Published private(set) var hostAwayLine: String?
    /// What the window is waiting on the host for, while it waits: a change on its way, or the plan being fetched.
    @Published fileprivate(set) var busyLine: String?
    /// A change is on its way to the host. The window still draws then, so a second change is refused until the first is back.
    private var sending = false
    /// A click or a key came while a change was on its way, and was not taken: the line at the foot says so until the wait is over.
    fileprivate var refusedWhileSending = false
    fileprivate var sendingSeconds = 0
    /// A plan on another machine is being fetched for the first time: how far it has come. The welcome
    /// page shows this in place of its choices, since a plan is on its way.
    @Published fileprivate(set) var fetchLine: String?
    /// The last change got no answer from the host: what it left at the foot goes when the host has answered again.
    private var changeGotNoAnswer = false
    private var refreshLogAfterAChange = false
    /// Reads the plan off the main thread, which is the window's and, in another app's window, that
    /// app's: reading a plan takes as long as the plan is large. Every read asked for and every change
    /// made from here has a number there, and a read's result is used only while its number is the newest.
    let reader = PlanReader()
    /// A change to a plan on this machine is under way, on a thread of its own.
    private var writing = false
    /// For the self-test only, which is a run with no person and so reads and writes here and waits:
    /// set for the few steps that try the threads, a change of the plan read off the main thread, a
    /// change written off it, the refusal said after it and undo taken in order.
    var selfTestUsesThreads = false
    /// A click or a key came while that change was being written, and was not taken. Said at the foot
    /// when the change is done and kept there: the change is over in a moment, and a line that went
    /// with it would be gone before anyone had read it.
    private var refusedWhileWriting = false
    /// Undo and redo asked for while a change to a plan on this machine was being written: taken in
    /// order when it is done, and not refused. Each acts on the history as the one before left it,
    /// which is what a held key means, and neither does anything with its result afterwards.
    private var stepsThatWait: [(inout EditHistory, inout Mutator) throws -> Void] = []
    var recent: [URL] { config.recent.filter { $0 != storeURL && FileManager.default.fileExists(atPath: $0.path) } }

    /// What the launch asked for. In Bocka's own app that is the process's command line; in another
    /// app's window it is what that app said, since the command line there is the other app's.
    private let launchArguments: [String]
    /// The plan is a part of another app's window: its controls are a bar of its own, since the
    /// window's toolbar, title and menu keys are the app's.
    let isHosted: Bool

    /// For Bocka's own app: the plan and the view are read from the command line, the environment and
    /// the config, and the model answers the app's delegate and its window-close guard.
    public convenience init() {
        self.init(arguments: ProcessInfo.processInfo.arguments, own: true)
    }

    /// For another app's window. `plan` is a folder or the address of a plan on another machine; nil
    /// shows the plan `bocka use` chose, or the page that offers to open one. `select` is an item to
    /// open first. The process's command line is not read, and nothing of the app is touched: not its
    /// delegate, its windows, its appearance.
    public convenience init(plan: String?, select: String? = nil) {
        self.init(arguments: ["bocka"] + (plan.map { ["--store", $0] } ?? []) + (select.map { ["--select", $0] } ?? []), own: false)
    }

    private init(arguments: [String], own: Bool) {
        launchArguments = arguments
        isHosted = !own
        if own { BockaDelegate.model = self } else { Headless.hosted = true }
        let process = ProcessInfo.processInfo
        // The self-test makes its own scratch stores. It must never open a real one.
        if SelfTest.isRequested { return }
        let flag = arguments.firstIndex(of: "--store").flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
        // `--store`, then BOCKA_STORE, then the config file, as the command reads them: the first that is
        // set. An ssh:// place there is a plan on another machine.
        let named = flag ?? process.environment["BOCKA_STORE"].flatMap { $0.isEmpty ? nil : $0 }
        if let named, RemotePlan.isRemote(named) {
            do { openRemote(try RemotePlan(named), atLaunch: true) } catch { message = "\(error)" }
        } else if named == nil, let plan = config.remote {
            openRemote(plan, atLaunch: true)
        } else if let found = StoreLocation.resolve(flag: flag, environment: process.environment, config: config) {
            open(found.url, remember: false, session: nil, away: nil, launchView: true)
        }
        applyLaunchView()
        if arguments.contains("--palette") { openPalette() }
        if arguments.contains("--sidebar-hidden") { columnVisibility = .doubleColumn }
        // A given list of Dojo's panes, read once, for a picture of the live link
        if let flag = arguments.firstIndex(of: "--live-file"), flag + 1 < arguments.count {
            liveFile = URL(fileURLWithPath: arguments[flag + 1])
            refreshLive()
        }
    }

    // MARK: Choosing the folder

    /// Opens a store. `remember` is for a folder the owner chose: it goes to the config the CLI reads.
    /// A launch flag or BOCKA_STORE wins for this run only and leaves the remembered folder alone.
    /// Opens the plan at an ssh:// address and remembers the choice, as `bocka use` does.
    func chooseRemote(_ text: String) {
        do {
            let plan = try RemotePlan(text.trimmingCharacters(in: .whitespacesAndNewlines))
            guard mayDropUnsaved() else { return }
            if !Headless.isRequested { try config.setRemote(plan) }
            message = nil
            openRemote(plan)
        } catch {
            message = "\(error)"
        }
    }

    /// What the launch asked to be shown: an item, a view, a note. Applied once a plan is open, which
    /// for a plan on another machine can be after the window is up.
    private func applyLaunchView() {
        guard hasStore else { return }
        let arguments = launchArguments
        if let flag = arguments.firstIndex(of: "--select"), flag + 1 < arguments.count { jump(to: arguments[flag + 1]) }
        if arguments.contains("--ready") { sidebar = .ready }
        if arguments.contains("--needs-you") { sidebar = .needsYou }
        if arguments.contains("--in-progress") { sidebar = .inProgress }
        if let flag = arguments.firstIndex(of: "--note"), flag + 1 < arguments.count { sidebar = .note(arguments[flag + 1]) }
    }

    /// Opens a plan that another machine holds: this machine's copy of it, brought up to the host
    /// first. With the host away the copy opens as it was filled last, and says so; with no copy
    /// yet there is nothing to show but the reason.
    /// `atLaunch` is for the plan the window starts with: what the launch asked to be shown is applied
    /// when its copy is open.
    func openRemote(_ plan: RemotePlan, atLaunch: Bool = false) {
        let session = RemoteSession(plan: plan)
        // A run with no person has no one to show progress to: it waits for the fill.
        if Headless.isRequested {
            var away: String?
            do {
                try session.fill()
            } catch {
                guard session.copy.state != nil else {
                    message = "\(error)"
                    return
                }
                away = session.lineWhenAway
            }
            open(session.copy.dir, remember: false, session: session, away: away)
            return
        }
        // The window is up while the plan is fetched, and says how far the fetch has come. With a copy
        // from before, that copy shows meanwhile; the first time there is only the line.
        let hadCopy = session.copy.state != nil
        let window = WeakAppModel(self)
        let bring = {
            session.bring(progress: { state in DispatchQueue.main.async { window.model?.fetching(session, state, hadCopy: hadCopy) } },
                          done: { error in DispatchQueue.main.async { window.model?.fetched(session, error, hadCopy: hadCopy) } })
        }
        if hadCopy {
            // The copy first, then the fetch: the fetch's end is told to the window that has this
            // session's plan open, and the copy is read off the main thread, so it is open a moment later.
            open(session.copy.dir, remember: false, session: session, away: nil, launchView: atLaunch) { [weak self] in
                guard let self, self.session === session else { return }
                self.busyLine = session.lineWhileFetching(nil)
                bring()
            }
        } else {
            message = nil
            fetchLine = session.lineWhileFetching(nil)
            bring()
        }
    }

    /// The fetch has come this far.
    fileprivate func fetching(_ session: RemoteSession, _ state: PlanCopy.Progress, hadCopy: Bool) {
        guard hadCopy ? self.session === session : !hasStore else { return }
        let line = session.lineWhileFetching(state)
        if hadCopy { busyLine = line } else { fetchLine = line }
    }

    /// The fetch is over: the plan as the host has it, or the reason it could not be fetched.
    fileprivate func fetched(_ session: RemoteSession, _ error: Error?, hadCopy: Bool) {
        if hadCopy {
            guard self.session === session else { return }
            busyLine = nil
            if error != nil { hostAwayLine = session.lineWhenAway } else { reloadFromDisk() }
        } else if !hasStore {
            fetchLine = nil
            if let error {
                message = "\(error)"
            } else {
                message = nil
                open(session.copy.dir, remember: false, session: session, away: nil, launchView: true)
            }
        }
    }

    /// What the regular question to the host came back with. On the main thread.
    fileprivate func took(_ outcome: RemoteSession.Outcome) {
        guard let session else { return }
        switch outcome {
        case .same:
            break
        case .filled:
            // What a change that got no answer left at the foot is out of date now: the plan is the host's again.
            if hostAwayLine != nil || changeGotNoAnswer { message = nil }
            changeGotNoAnswer = false
            hostAwayLine = nil
            reloadFromDisk()
        case .away:
            // A change that got no answer stays said for as long as the host is away.
            let line = changeGotNoAnswer ? session.lineWhenAChangeGotNoAnswer : session.lineWhenAway
            if hostAwayLine != line { hostAwayLine = line }
        }
    }

    /// Asks the host every five seconds whether anything changed, as Dojo's list of panes is read.
    /// The question is asked off the main thread; its answer comes back to it.
    private func watchHost() {
        sessionTimer?.invalidate()
        sessionTimer = nil
        guard session != nil, !Headless.isRequested else { return }
        let window = WeakAppModel(self)
        sessionTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in
            window.model?.session?.poll { outcome in
                DispatchQueue.main.async { window.model?.took(outcome) }
            }
        }
    }

    func open(_ url: URL, remember: Bool) {
        open(url, remember: remember, session: nil, away: nil)
    }

    /// Opens the plan in `url`: asks for it to be read, off the main thread, and shows it when it is
    /// here. Meanwhile the window says that it reads, on its first page when it shows no plan yet and at
    /// its foot when it shows another. `launchView` is for a plan opened as the window starts: what the
    /// launch asked to be shown is applied once the plan is open. `then` runs after that, on the main
    /// thread. A run with no person (the self-test, a picture) reads here and waits: it looks at the
    /// result at once.
    private func open(_ url: URL, remember: Bool, session: RemoteSession?, away: String?, launchView: Bool = false,
                      then: (() -> Void)? = nil) {
        guard FileManager.default.fileExists(atPath: url.path) else {
            message = "The plan folder is not there: \(url.path). If it is in a synced folder, check that the sync client is running."
            return
        }
        guard StoreFolder.isStore(url) else {
            message = "\(url.path) is not a plan folder."
            return
        }
        let since = config.lastLook(at: url)
        if Headless.isRequested {
            finishOpen(url, Result { try PlanRead.now(url, since: since) }, remember: remember, session: session, away: away,
                       launchView: false)
            then?()
            return
        }
        let line = "Reading the plan in \(url.lastPathComponent)."
        if hasStore { busyLine = line } else { fetchLine = line }
        let window = WeakAppModel(self)
        reader.read(url, since: since) { number, result in
            DispatchQueue.main.async {
                // Overtaken while it was on its way here: another plan was asked for, or this one changed.
                guard let model = window.model, model.reader.isNewest(number) else { return }
                model.finishOpen(url, result, remember: remember, session: session, away: away, launchView: launchView)
                then?()
            }
        }
    }

    private func finishOpen(_ url: URL, _ result: Result<PlanRead, Error>, remember: Bool, session: RemoteSession?, away: String?,
                            launchView: Bool) {
        if fetchLine?.hasPrefix("Reading the plan in ") == true { fetchLine = nil }
        if busyLine?.hasPrefix("Reading the plan in ") == true { busyLine = nil }
        do {
            let read = try result.get()
            var opened = Mutator(dir: url, store: read.store, actor: Actor.app, keeper: reader.keeper)
            opened.host = session
            guard mayDropUnsaved() else { return }
            // A run with no person never touches the owner's remembered folder.
            if remember, !Headless.isRequested { try config.setStore(url) }
            rememberLookOnLeaving()
            self.session = session
            hostAwayLine = away
            busyLine = nil
            sending = false
            // While a change is on its way the window goes on drawing, and counts the seconds once the host is slow.
            let window = WeakAppModel(self)
            session?.whileWaiting = { answered in
                let started = Date()
                var shown = 0
                while !answered() {
                    // The app's events are taken HERE while the change is on its way. Left on the queue they
                    // would wait and be done afterwards: a second click sent as a second change, or a toggle
                    // clicked twice undoing itself. What draws and times goes on; a click or a key is not
                    // taken, and the line at the foot says so.
                    while let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.02), inMode: .default, dequeue: true) {
                        // Only the plan's own clicks and keys are not taken. The app's events all come
                        // through here, and a click or a key meant for another part of the window, or for
                        // another window, is not the plan's to drop: it goes on as it would have.
                        if PlanEvents.isInput(event), PlanEvents.arePlans(event, window.model) {
                            if let model = window.model, let session = model.session,
                               event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown || event.type == .keyDown,
                               !model.refusedWhileSending {
                                model.refusedWhileSending = true
                                model.busyLine = session.lineWhileSending(seconds: model.sendingSeconds, refused: true)
                            }
                        } else {
                            NSApp.sendEvent(event)
                        }
                        if answered() { break }
                    }
                    let seconds = Int(Date().timeIntervalSince(started))
                    if seconds != shown, seconds >= 2, let model = window.model, let session = model.session {
                        shown = seconds
                        model.sendingSeconds = seconds
                        model.busyLine = session.lineWhileSending(seconds: seconds, refused: model.refusedWhileSending)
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
            selectedItem = nil
            expanded = []
            query = ""
            message = nil
            sidebar = opened.store.projects.first.map { .project($0.id) }
            // A copy changes only when this window fills it, and the window reads it again then.
            if session == nil {
                watcher = StoreWatcher(url: url) { [weak self] in self?.reloadFromDisk() }
            } else {
                watcher = nil
            }
            watchHost()
            log = read.log
            claimPlaces = read.places
            overview = read.overview
            watchLive()
            if launchView { applyLaunchView() }
        } catch {
            message = "\(error)"
        }
    }

    /// Back to the welcome view, for the self-test.
    func closeStore() {
        mutator = nil
        storeURL = nil
        watcher = nil
        session = nil
        hostAwayLine = nil
        watchHost()
        history = EditHistory()
        selectedItem = nil
        sidebar = nil
        log = []
    }

    private func pick(_ prompt: String, files: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.message = prompt
        panel.canChooseFiles = files
        panel.canChooseDirectories = !files
        panel.canCreateDirectories = !files
        panel.allowsMultipleSelection = false
        if files { panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText, .plainText] }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseFolder() {
        if let url = pick("Choose a plan folder.") { open(url, remember: true) }
    }

    func createPlan() {
        guard let url = pick("Choose or create an empty folder for the new plan. A folder that is backed up is a good home.") else { return }
        createPlan(at: url)
    }

    func createPlan(at url: URL) {
        guard mayDropUnsaved() else { return }
        do {
            try StoreFolder.create(at: url)
            open(url, remember: true)
        } catch {
            message = "\(error)"
        }
    }

    func pickPlanFile() -> URL? { pick("Choose the plan file.", files: true) }
    func pickArchive() -> URL? { pick("Choose the plan's archive folder.") }
    func pickDestination() -> URL? { pick("Choose or create an empty folder for the imported plan.") }

    var selectedNote: Note? {
        guard case .note(let name)? = sidebar else { return nil }
        return store.notes.first { $0.name == name }
    }

    var isSearching: Bool { !query.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The staircase for the selected project, or the flat matches while searching. Asked at every
    /// drawing of the outline, and worked out again only when the plan, the project, what is expanded or
    /// the search changed.
    var rows: [OutlineRow] {
        let key = RowsKey(plan: plansSet, project: outlineProject, completed: inCompleted, expanded: expanded,
                          query: isSearching ? query : nil)
        if let kept = rowsKept, kept.key == key { return kept.rows }
        let rows = workRowsOut()
        // Edits to titles, holds and other fields usually leave the row
        // identities and positions intact. Keep the same array in that case.
        if let kept = rowsKept, kept.rows == rows {
            rowsKept = (key, kept.rows)
            return kept.rows
        }
        rowsKept = (key, rows)
        return rows
    }

    private func workRowsOut() -> [OutlineRow] {
        if isSearching {
            return store.search(query).map { OutlineRow(id: $0.id, depth: 0, hasChildren: false) }
        }
        guard let project = outlineProject else { return [] }
        var rows: [OutlineRow] = []
        func walk(_ parent: String, depth: Int) {
            for item in outlineChildren(of: parent) {
                let children = !outlineChildren(of: item.id).isEmpty
                rows.append(OutlineRow(id: item.id, depth: depth, hasChildren: children))
                if children, expanded.contains(item.id) { walk(item.id, depth: depth + 1) }
            }
        }
        walk(project, depth: 0)
        return rows
    }

    func form(for id: String) -> DraftForm {
        if let form = forms[id] { return form }
        let form = DraftForm()
        forms[id] = form
        return form
    }

    func hasDraft(_ id: String) -> Bool { forms[id]?.draft != nil }

    /// The items with an open edit, in plan order, and any that have gone from the plan after them.
    private var unsavedIDs: [String] {
        let open = Set(forms.filter { $0.value.draft != nil }.keys)
        let order = store.planOrder().map(\.id).filter(open.contains)
        return order + open.subtracting(order).sorted()
    }

    /// What must be asked before the open edits are dropped, or nil when there are none.
    var unsavedQuestion: UnsavedQuestion? {
        let ids = unsavedIDs
        guard !ids.isEmpty else { return nil }
        var lines = ids.prefix(5).map { id in store.item(id).map { "\(id) \($0.title)" } ?? id }
        if ids.count > 5 { lines.append("and \(ids.count - 5) more") }
        return UnsavedQuestion(ids: ids, text: lines.joined(separator: "\n"))
    }

    /// Who answers. The owner, unless the self-test has put itself here.
    var answerUnsaved: (UnsavedQuestion) -> UnsavedAnswer = AppModel.askOwner

    /// A run with no person never shows the alert.
    private static func askOwner(_ question: UnsavedQuestion) -> UnsavedAnswer {
        if Headless.isRequested { return .cancel }
        let alert = NSAlert()
        // In another app the question is the plan's own window, and light as the plan is.
        if Headless.hosted { alert.window.appearance = NSAppearance(named: .aqua) }
        alert.messageText = question.ids.count == 1 ? "An edit is not saved" : "\(question.ids.count) edits are not saved"
        alert.informativeText = question.text
        alert.addButton(withTitle: "Review")
        alert.addButton(withTitle: "Discard")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .review
        case .alertSecondButtonReturn: return .discard
        default: return .cancel
        }
    }

    /// Asks before anything that would drop the open edits. There is no "save all": a save can be
    /// refused, and a refusal must be seen. True means go on.
    func mayDropUnsaved() -> Bool {
        guard let question = unsavedQuestion else { return true }
        switch answerUnsaved(question) {
        case .review:
            if let first = question.ids.first { jump(to: first) }
            return false
        case .cancel:
            return false
        case .discard:
            for form in forms.values { form.draft = nil }
            forms = [:]
            return true
        }
    }

    /// One line for the copies a sync client left, from what the store already found.
    var conflictBanner: String? {
        let copies = store.conflictCopies
        guard !copies.isEmpty else { return nil }
        let names = copies.map { ($0 as NSString).lastPathComponent }.joined(separator: ", ")
        let count = copies.count == 1 ? "1 sync conflict copy" : "\(copies.count) sync conflict copies"
        // A copy of the change log needs no hand; the next change folds it back in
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

    func showFirstConflict() {
        if let url = firstConflictURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }

    /// A click on the glyph of an item with a note opens the status menu: closing it, which drops
    /// the note, must be a choice.
    func opensMenu(_ item: Item) -> Bool { item.statusNote != nil }

    /// What a one-line question starts from: the note, when it is the note being edited.
    func prefill(_ prompt: Prompt) -> String {
        guard case .statusNote(let id, let status) = prompt, let item = store.item(id), item.status == status else { return "" }
        return item.statusNote ?? ""
    }

    /// In a project's list a header counts the open items below it; in its completed mirror, the
    /// closed ones.
    func counterText(_ id: String) -> String? {
        guard let below = store.below(id) else { return nil }
        return inCompleted ? "\(below.total - below.open)" : below.label(showClosed: false)
    }
    func counterHelp(_ id: String) -> String? {
        guard let below = store.below(id) else { return nil }
        return inCompleted ? "\(below.total - below.open) closed of \(below.total) below this one" : below.help
    }

    /// The project whose staircase the outline shows: its list, or its completed mirror.
    var outlineProject: String? {
        switch sidebar {
        case .project(let project)?, .completed(let project)?: return project
        default: return nil
        }
    }

    /// The outline is a project's completed mirror.
    var inCompleted: Bool {
        if case .completed? = sidebar { return true }
        return false
    }

    /// What the outline lists under a parent: open work in a project's list, closed work (and the
    /// path to it) in its completed mirror.
    func outlineChildren(of parent: String) -> [Item] {
        inCompleted ? outline.completedChildren(of: parent) : outline.openChildren(of: parent)
    }

    func toggle(_ id: String) {
        if expanded.contains(id) {
            expanded.remove(id)
        } else {
            expanded.insert(id)
        }
    }

    // MARK: Keys and the command menu

    /// Whether a plain key may act on the selected row. A sheet, the editor or the command menu has it
    /// otherwise; a text field is checked where the key arrives.
    private var rowKeysLive: Bool {
        isEditable && prompt == nil && !importing && !paletteOpen && !editorOpen && selectedItem != nil
    }

    /// A plain key on the selected row. True when it did something.
    func statusKey(_ key: String) -> Bool {
        guard rowKeysLive, let status = ItemStatus.forKey(key), let id = selectedItem, let item = store.item(id) else { return false }
        guard item.status != status else { return true }
        // A status with a note asks in a sheet, which says what it does.
        if status.requiresNote {
            choose(status, for: item)
        } else if perform({ try $0.setStatus(id, status) }) != nil {
            notice = "\(id) set to \(status.rawValue). Cmd-Z undoes."
        }
        return true
    }

    func focusSearch() { searchFocus += 1 }

    func openPalette() {
        guard hasStore else { return }
        paletteQuery = ""
        paletteIndex = 0
        paletteOpen = true
    }

    func closePalette() { paletteOpen = false }

    var paletteEntries: [PaletteEntry] {
        Palette.results(paletteQuery, actions: paletteActions.map(\.entry), store: store)
    }

    func movePalette(by step: Int) {
        let count = paletteEntries.count
        guard count > 0 else { return }
        paletteIndex = (paletteIndex + step + count) % count
    }

    /// Runs the entry, by default the one marked.
    func runPalette(_ entry: PaletteEntry? = nil) {
        let entries = paletteEntries
        guard let chosen = entry ?? (entries.indices.contains(paletteIndex) ? entries[paletteIndex] : nil) else { return }
        paletteOpen = false
        switch chosen.target {
        case .action(let name): paletteActions.first { $0.entry.target == .action(name) }?.run()
        case .item(let id): jump(to: id)
        case .note(let name): sidebar = .note(name)
        }
    }

    private var paletteActions: [(entry: PaletteEntry, run: () -> Void)] {
        func action(_ name: String, _ title: String, key: String? = nil, _ run: @escaping () -> Void) -> (PaletteEntry, () -> Void) {
            (PaletteEntry(target: .action(name), title: title, key: key), run)
        }
        var list = [
            action("ready", "Go to Ready", key: "\u{2318}1") { [weak self] in self?.sidebar = .ready },
            action("inProgress", "Go to In progress", key: "\u{2318}2") { [weak self] in self?.sidebar = .inProgress },
            action("needsYou", "Go to Needs you", key: "\u{2318}3") { [weak self] in self?.sidebar = .needsYou },
            action("search", "Search", key: "\u{2318}F") { [weak self] in self?.focusSearch() },
            action("markSeen", "Mark changes as seen") { [weak self] in self?.markSeen() },
        ]
        if isEditable {
            if let parent = newItemParent {
                list.append(action("newItem", "New item", key: "\u{2318}N") { [weak self] in self?.prompt = .newItem(parent: parent) })
            }
            list.append(action("newProject", "New project") { [weak self] in self?.prompt = .newProject })
        }
        guard let id = selectedItem, let item = store.item(id) else { return list }
        list.append(action("copyID", "Copy ID \(id)") { [weak self] in self?.copyID(id) })
        guard isEditable, item.kind != .project else { return list }
        list.append(action("edit", "Edit \(id)") { [weak self] in self?.editCommand = .open })
        for status in ItemStatus.allCases where status != item.status {
            let title = status.requiresNote ? "Set status: \(status.rawValue)..." : "Set status: \(status.rawValue)"
            list.append(action("status-\(status.rawValue)", title, key: status.key.uppercased()) { [weak self] in self?.choose(status, for: item) })
        }
        list.append(action("hold", "Put on hold...") { [weak self] in self?.prompt = .hold(id: id) })
        list.append(action("move", "Move to...", key: "\u{21E7}\u{2318}M") { [weak self] in self?.prompt = .moveTo(id: id) })
        if item.claimedBy != nil {
            list.append(action("release", "Release claim") { [weak self] in self?.release(id) })
        } else if store.readiness(of: item).isReady {
            list.append(action("claim", "Claim") { [weak self] in self?.claim(id) })
        }
        return list
    }

    /// The notes the sidebar lists. Shut, it still lists the one that is open, so the selection is
    /// never out of sight.
    var sidebarNotes: [Note] {
        notesOpen ? store.notes : store.notes.filter { sidebar == .note($0.name) }
    }

    var footerName: String { store.name }

    var footerPath: String {
        if let session { return session.plan.text }
        return (storeURL?.path ?? "").replacingOccurrences(of: NSHomeDirectory(), with: "~")
    }

    /// Back to the overview from an open item, by Escape or a click on empty space in any list.
    /// True when there was an item to close, so the key is used only then.
    @discardableResult
    func showOverview() -> Bool {
        guard selectedItem != nil else { return false }
        selectedItem = nil
        return true
    }

    /// Escape on the plan: back to the overview, unless the editor, a prompt or an import has the key.
    /// A read-only plan gets back too.
    func escapeKey() -> Bool {
        guard prompt == nil, !importing, !editorOpen else { return false }
        return showOverview()
    }

    /// Opens an item where you are. A click in In progress shows it in the detail pane and
    /// leaves the list you were reading; `showInList()` goes to it in its project.
    func openInPlace(_ id: String) {
        guard store.item(id) != nil else { return }
        selectedItem = id
    }

    /// The open item was reached from a list that is not its own (Ready, In progress, Needs you, a
    /// search), so the detail pane offers the way to it in its list.
    var selectionIsOutsideItsList: Bool {
        guard let id = selectedItem, let home = homeList(of: id) else { return false }
        return sidebar != home || isSearching
    }

    /// The list an item lives in: its project's, or the project's completed mirror when nothing
    /// in its subtree is open. `jump(to:)` goes there.
    func homeList(of id: String) -> SidebarEntry? {
        guard let item = store.item(id) else { return nil }
        let inList = store.subtree(of: id).contains { $0.status.isOpen }
        return inList ? .project(item.project) : .completed(item.project)
    }

    /// Goes to the open item in its project's list (the button on an item opened in place).
    func showInList() {
        if let id = selectedItem { jump(to: id) }
    }

    /// A note's title and text from the note view's editor. `base` is the note as the editor
    /// opened it: a note changed on disk meanwhile is not overwritten. True when the change was written.
    @discardableResult
    func saveNote(_ name: String, title: String, body: String, base: Note) -> Bool {
        guard store.notes.first(where: { $0.name == name }) == base else {
            message = "The note changed on disk while you were editing. Nothing was written: copy your text, Cancel and edit again."
            return false
        }
        return perform { try $0.editNote(name, NoteEdit(title: title, body: body)) } != nil
    }

    /// Takes a note out of every view into notes/retired/ (undo brings it back).
    func retireNote(_ name: String) {
        guard perform({ try $0.retireNote(name) }) != nil else { return }
        if sidebar == .note(name) { sidebar = nil }
    }

    func jump(to id: String) {
        guard let home = homeList(of: id) else { return }
        query = ""
        sidebar = home
        expanded.formUnion(store.ancestors(of: id))
        selectedItem = id
        scrollTarget = id
    }

    // MARK: Changing the store

    /// Runs `work` on a thread of its own and keeps the app's events going until it is done. A change
    /// reads the whole plan under the plan's lock before it writes, which takes as long as the plan is
    /// large; on the main thread that is a window, or the app around this plan, that does not answer.
    /// The work is an escaping closure with nothing lent to the thread: lent, the thread can still be
    /// letting go of it when this returns, and the language ends the program when it finds that.
    private func whileTheWindowGoesOn<T>(_ work: @escaping () -> T) -> T {
        let done = DispatchSemaphore(value: 0)
        let box = WorkResult<T>()
        Thread.detachNewThread {
            box.value = work()
            done.signal()
        }
        while done.wait(timeout: .now()) != .success { takeEventsWhileWriting() }
        return box.value!
    }

    /// The app's events while a change to a plan on this machine is written, taken here as they are
    /// while a change is on its way to a host, and for the same reason: left on the queue they would be
    /// done afterwards, a toggle clicked twice undoing itself. What is not the plan's goes on as it
    /// would have. Of the plan's own, the key for undo and redo goes on to the menu as it always does,
    /// which asks `undo` or `redo` here, and those keep it to be taken in order; any other click or key
    /// is not taken, and the foot says so when the change is done.
    private func takeEventsWhileWriting() {
        guard let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) else {
            return
        }
        let isUndoKey = event.type == .keyDown && event.modifierFlags.contains(.command)
            && event.charactersIgnoringModifiers?.lowercased() == "z"
        guard PlanEvents.isInput(event), PlanEvents.arePlans(event, self), !isUndoKey else {
            NSApp.sendEvent(event)
            return
        }
        if event.type == .leftMouseDown || event.type == .rightMouseDown || event.type == .otherMouseDown || event.type == .keyDown {
            refusedWhileWriting = true
        }
    }

    /// One change, with what the window shows beside the plan afterwards. A plan on this machine: on a
    /// thread of its own, the lists worked out there too. A plan on another machine: here, since its
    /// session keeps the window going while the host is asked. A run with no person: here, with no one
    /// to keep a window going for.
    private func change<T>(_ working: inout Mutator, _ work: @escaping (inout Mutator) throws -> T) -> (Result<T, Error>, PlanRead?) {
        guard session == nil, !Headless.isRequested || selfTestUsesThreads, let url = storeURL else {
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

    /// After a change: if a click or a key came while it was under way and was not taken, the foot says
    /// so, after whatever the change itself has to say, and goes on saying it. In the same words for a
    /// plan on this machine and one on another, apart from the host's name.
    private func sayWhatWasNotTaken() {
        guard refusedWhileWriting || refusedWhileSending else { return }
        refusedWhileWriting = false
        refusedWhileSending = false
        let line = session.map { NotTaken.whileSent(to: $0.plan.host) } ?? NotTaken.whileWritten
        message = (message.map { $0 + " " } ?? "") + line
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

    /// Runs one operation of the mutation layer and keeps what it returned for undo.
    @discardableResult
    func perform(_ operation: @escaping (inout Mutator) throws -> ChangeSet) -> ChangeSet? {
        if notice != nil { notice = nil }
        guard mayChangeNow() else { return nil }
        guard var working = mutator else { return nil }
        let plan = storeURL
        beginSending()
        defer { takeAStepThatWaited() }
        let (result, beside) = change(&working, operation)
        sending = false
        if busyLine != nil { busyLine = nil }
        // What was written goes out even when the operation refused after a write.
        let written = working.takeWritten()
        // The app went on meanwhile: if another plan was opened, the result is not shown over it.
        guard storeURL == plan else { return nil }
        listsWithTheRead = beside?.lists
        mutator = working
        var succeeded = false
        if case .success = result { succeeded = true }
        // The window shows this change now: no read asked for before it may land over it.
        if succeeded || !written.isEmpty { reader.changed() }
        gather(written)
        defer {
            if let beside {
                log = beside.log
                claimPlaces = beside.places
                overview = beside.overview
            } else if refreshLogAfterAChange {
                refreshLogAfterAChange = false
                refreshLog()
            }
        }
        switch result {
        case .success(let set):
            history.record(set)
            message = working.logFailure.map { "The change is made, but the log line was not written: \($0)" }
            // No watcher tells a window on a copy that its files changed: the copy was filled before the call returned.
            if session != nil { refreshLogAfterAChange = true }
            sayWhatWasNotTaken()
            return set
        case .failure(let error):
            message = "\(error)"
            sayWhatWasNotTaken()
            hostDidNotTake(error)
            if session != nil { refreshLogAfterAChange = true }
            return nil
        }
    }

    /// A sync client or an agent changed the folder. If it has gone, the last good state stays up.
    /// Read off the main thread and shown when it is here: reads can follow each other closely, so one
    /// that a newer has overtaken is dropped, and so is one asked for before a change made from this
    /// window. A run with no person reads here and waits, since it looks at the result at once.
    func reloadFromDisk() {
        guard let url = storeURL, mutator != nil else { return }
        if Headless.isRequested, !selfTestUsesThreads {
            take(Result { try PlanRead.now(url, since: lastLook) })
            return
        }
        let window = WeakAppModel(self)
        reader.read(url, since: lastLook) { number, result in
            DispatchQueue.main.async {
                guard let model = window.model, model.reader.isNewest(number), model.storeURL == url else { return }
                model.take(result)
            }
        }
    }

    /// A read of the plan that is open, taken on the main thread: nothing here reads a file.
    private func take(_ result: Result<PlanRead, Error>) {
        do {
            let read = try result.get()
            listsWithTheRead = read.lists
            mutator?.take(read.store)
            log = read.log
            claimPlaces = read.places
            overview = read.overview
        } catch {
            message = "\(error)"
        }
    }

    private func refreshLog() {
        log = storeURL.map { ChangeLog.read($0, limit: 500) } ?? []
        // Where each claim was made, from the few lines that carry a pane
        claimPlaces = storeURL.map(Live.places) ?? [:]
        // Its own read: more than the last 500 entries can have come in since the last look.
        let news = storeURL.map { ChangeLog.read($0, since: lastLook, limit: lastLook == nil ? 100 : nil) } ?? []
        overview = Overview(log: news, since: lastLook, store: store)
    }

    /// A new question from the detail pane, with its answers. A refusal leaves the form open.
    @discardableResult
    func saveDecision(_ id: String, question: String, labels: [String], whys: [String]) -> Bool {
        let options = zip(labels, whys).filter { !$0.0.trimmingCharacters(in: .whitespaces).isEmpty }.map { OwnerOption($0.0, why: $0.1) }
        return perform { try $0.setOwnerDecision(id, question, options: options) } != nil
    }

    /// Everything so far counts as seen.
    func markSeen() {
        let now = Mutator.utcTimestamp()
        lastLook = now
        rememberLook(now: now)
        refreshLog()
    }

    /// The overview is up whenever a plan is open with no item selected. A stretch that was long
    /// enough stays counted after it ends.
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
        overviewSeen || overviewUpSince.map { clock().timeIntervalSince($0) >= AppModel.overviewLookSeconds } == true
    }

    /// What quitting or leaving the plan makes of the last look: a look only if the overview stayed up
    /// long enough to be read, so changes nobody saw stay listed next time. The app opens on the
    /// overview, so a moment on it is not a look.
    func lookOnLeaving(now: String) -> String? { overviewLooked ? now : nil }

    func rememberLookOnLeaving() {
        if let look = lookOnLeaving(now: Mutator.utcTimestamp()) { rememberLook(now: look) }
    }

    /// Kept on Mark as seen, and on quitting and leaving a plan, so what the pane lists stays put while
    /// the owner reads it and goes through it. It goes in the config folder, never the plan.
    func rememberLook(now: String) {
        guard let url = storeURL, !Headless.isRequested else { return }
        do {
            try config.setLastLook(now, at: url)
        } catch {
            message = "The last look was not kept: \(error)"
        }
    }

    /// The latest entries for one item.
    func history(of id: String) -> [LogEntry] {
        Array(log.filter { $0.ids.contains(id) }.prefix(6))
    }

    func undo() {
        if notice != nil { notice = nil }
        step { try $0.undo(with: &$1) }
    }

    func redo() {
        if notice != nil { notice = nil }
        step { try $0.redo(with: &$1) }
    }

    private func step(_ action: @escaping (inout EditHistory, inout Mutator) throws -> Void) {
        // On a plan on this machine an undo or a redo asked for while a change is being written is taken
        // in order when it is done; everything else is refused.
        if session == nil, writing {
            stepsThatWait.append(action)
            return
        }
        // Undo and redo go to the host as a change does: said before they go, and an absence is shown as one.
        guard mayChangeNow() else { return }
        guard var working = mutator else { return }
        let plan = storeURL
        beginSending()
        defer { takeAStepThatWaited() }
        // The history goes with the change to its thread and comes back with it: the app goes on
        // meanwhile and reads the one it holds.
        let steps = WorkResult<EditHistory>()
        steps.value = history
        let (result, beside) = change(&working) { mutator in
            var held = steps.value!
            defer { steps.value = held }
            try action(&held, &mutator)
        }
        sending = false
        if busyLine != nil { busyLine = nil }
        let written = working.takeWritten()
        guard storeURL == plan else { return }
        listsWithTheRead = beside?.lists
        mutator = working
        history = steps.value!
        var succeeded = false
        if case .success = result { succeeded = true }
        if succeeded || !written.isEmpty { reader.changed() }
        gather(written)
        if let beside {
            log = beside.log
            claimPlaces = beside.places
            overview = beside.overview
        } else if session != nil {
            refreshLog()
        }
        switch result {
        case .success:
            message = nil
        case .failure(let error):
            message = "\(error)"
            hostDidNotTake(error)
        }
        sayWhatWasNotTaken()
    }

    /// Whether a change may go to the host now. Every change of the window comes through `perform` or
    /// `step`, so this is the one place that refuses it, whatever control asked, Save in an open editor
    /// too: while another change is on its way, and while the host is away, when the window has said
    /// nothing can be changed. A refusal is said at the foot at once, and nothing is kept to do later.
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
            return false
        }
        if hostAwayLine != nil {
            message = session.lineWhenWritingIsOff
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
    }

    /// A change, an undo or a redo that the host did not do. If the host is away the window says so and
    /// stops offering changes; an answer that never came is not a refusal, the host may have done it.
    private func hostDidNotTake(_ error: Error) {
        guard let session, session.away != nil else { return }
        changeGotNoAnswer = !(error is MutationError)
        hostAwayLine = changeGotNoAnswer ? session.lineWhenAChangeGotNoAnswer : session.lineWhenAway
    }

    // MARK: The live link with Dojo

    /// Dojo's list of panes; the self-test gives its own.
    var liveFile = LivePane.standardFile
    /// The panes as Dojo last listed them, nil while Dojo is not running.
    @Published private(set) var livePanes: [LivePane]?
    private(set) var claimPlaces: [String: (claimant: String, place: ClaimPlace?)] = [:]
    private var liveTimer: Timer?

    /// Reads Dojo's list again, every few seconds while a plan is open. A run with no person reads it only
    /// when its test asks, so a picture never shows the owner's panes.
    func watchLive() {
        guard liveTimer == nil, !Headless.isRequested else { return }
        refreshLive()
        liveTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.refreshLive() }
    }

    func refreshLive() {
        let now = LivePane.read(liveFile)
        if now != livePanes { livePanes = now }
    }

    /// What In progress says of a claim's pane, or nil: no Dojo, or not claimed in a pane on this machine.
    func liveStatus(_ item: Item) -> LiveStatus? {
        LiveStatus.of(item, places: claimPlaces, panes: livePanes, machine: pushMachine(), now: clock(), claims: store.claims())
    }

    // MARK: Telling the session that should act

    /// How the owner's changes leave the app. None in a run with no person; the self-test gives its own.
    var pushTransport: PushTransport? = Headless.isRequested || SelfTest.isRequested ? nil : DojoSend.standard()
    /// How long the owner's changes gather before they go, so a run of edits goes out together.
    var pushDelay: Double = 5
    /// The pane told when no claim holder can be named, set with bocka coordinator.
    lazy var pushCoordinator: (URL) -> String? = { [config] in config.coordinator(at: $0) }
    /// This machine's name for claims made in its Dojo (BockaConfig.machine).
    lazy var pushMachine: () -> String? = { [config] in config.machine }
    private(set) var pushPending: [LogEntry] = []
    private var pushPlan: URL?
    private var pushDue: DispatchWorkItem?

    /// Keeps what the owner just wrote, and sends it after the delay.
    private func gather(_ entries: [LogEntry]) {
        let owner = entries.filter { $0.actor == Actor.app }
        guard let storeURL, pushTransport != nil, !owner.isEmpty else { return }
        // A change to another plan goes out with its own plan's coordinator.
        if pushPlan != nil, pushPlan != storeURL { flushPush() }
        pushPlan = storeURL
        pushPending += owner
        guard pushDue == nil else { return }
        let due = DispatchWorkItem { [weak self] in self?.flushPush() }
        pushDue = due
        DispatchQueue.main.asyncAfter(deadline: .now() + pushDelay, execute: due)
    }

    /// Sends what has gathered, now, and returns what went to the transport. `waiting` holds the caller
    /// until Dojo's command has had each line, for quitting.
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

    // MARK: Commands

    /// A click on the glyph: open to done, done back to open.
    func toggleStatus(_ item: Item) {
        guard !opensMenu(item) else { return }
        perform { try $0.setStatus(item.id, item.status.isOpen ? .done : .open) }
    }

    func choose(_ status: ItemStatus, for item: Item) {
        if status.requiresNote {
            prompt = .statusNote(id: item.id, status: status)
        } else {
            perform { try $0.setStatus(item.id, status) }
        }
    }

    /// A child of the selected item, or a segment in the selected project.
    var newItemParent: String? {
        if let selected = selectedItem, store.item(selected) != nil { return selected }
        if case .project(let project)? = sidebar { return project }
        return nil
    }

    func answer(_ prompt: Prompt, with text: String, second: String = "") {
        switch prompt {
        case .remotePlan:
            chooseRemote(text)
        case .newProject:
            let letters = text.trimmingCharacters(in: .whitespaces)
            if perform({ try $0.createProject(letters, title: second) }) != nil { sidebar = .project(letters) }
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

    /// Option-Up and Option-Down among the siblings the outline shows.
    func moveSelected(by step: Int) {
        guard let id = selectedItem, let parent = store.item(id)?.parent else { return }
        let siblings = outlineChildren(of: parent)
        guard let index = siblings.firstIndex(where: { $0.id == id }), siblings.indices.contains(index + step) else { return }
        let neighbour = siblings[index + step].id
        perform { try $0.reorder(id, step < 0 ? .before(neighbour) : .after(neighbour)) }
        scrollTarget = id
    }

    func clearMarker(_ marker: String, on item: Item) {
        let rest = item.markers.filter { $0 != marker }
        perform { try $0.edit(item.id, ItemEdit(markers: rest)) }
    }

    func claim(_ id: String) {
        perform { try $0.claim(id, as: Actor.app) }
    }

    func release(_ id: String) {
        perform { try $0.release(id) }
    }

    // MARK: The priority queue

    /// The item's place in the owner's priority queue, counting from 1, and the queue's length.
    func queuePlace(_ id: String) -> (place: Int, of: Int)? {
        sidebarLists.queuePlace(id)
    }

    /// Puts an item at the end of the priority queue, or takes it out.
    func setQueued(_ id: String, _ queued: Bool) {
        perform { try $0.setPriority(id, queued ? .end : nil) }
    }

    /// Moves a queued item one place up or down; at either end nothing moves.
    func moveInQueue(_ id: String, up: Bool) {
        let queue = store.priorityQueue()
        guard let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let next = up ? index - 1 : index + 1
        guard queue.indices.contains(next) else { return }
        perform { try $0.setPriority(id, up ? .before(queue[next].id) : .after(queue[next].id)) }
    }

    func copyID(_ id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(id, forType: .string)
    }

    /// `payload` is the text the drag carried. Only a card's own drag carries its ID: `dragging` can
    /// be left over from a drag that was let go elsewhere, and any text can arrive from another app.
    func drop(_ dragged: String, on target: String, zone: DropZone, payload: String?) {
        dragging = nil
        guard payload == dragged, let plan = DropPlan.plan(store, dragged: dragged, target: target, zone: zone) else { return }
        perform { try $0.move(dragged, parent: plan.parent, plan.position) }
        if zone == .into { expanded.insert(target) }
    }
}

/// What a thread hands back to the one that waits for it.
private final class WorkResult<T>: @unchecked Sendable {
    var value: T?
}

/// The model, held weakly, for an answer that comes back from another thread to the main one.
final class WeakAppModel: @unchecked Sendable {
    weak var model: AppModel?
    init(_ model: AppModel) { self.model = model }
}
