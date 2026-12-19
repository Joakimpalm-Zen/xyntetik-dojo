import AppKit
import BockaCore
import SwiftUI

/// The plan's window as a library: what a program needs to show a plan, whether it is Bocka's own
/// app or another app that gives the plan a part of its window. A program makes one `AppModel`,
/// calls `BockaShell.begin()` before its first window, shows `BockaPlanView`, and adds
/// `BockaCommands` to its menu bar and `BockaDelegate`'s answers to its own delegate.
public enum BockaShell {
    /// Once, before the first window.
    public static func begin() {
        // A legacy scroller paints a white track on the paper. In the argument domain, so nothing is saved.
        UserDefaults.standard.setVolatileDomain(["AppleShowScrollBars": "WhenScrolling"], forName: UserDefaults.argumentDomain)
        Headless.begin()
        BockaDelegate.guardWindowClose()
    }
}

/// The plan: sidebar, lists and the open item, dressed as Bocka dresses it.
public struct BockaPlanView: View {
    private let model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    public var body: some View {
        ContentView()
            .environmentObject(model)
            .font(Theme.body)
            .foregroundStyle(Color(Theme.ink))
            .tint(Color(Theme.controlTint))
            .onAppear {
                Theme.dress()
                Shot.armIfRequested()
                SelfTest.armIfRequested(model)
            }
    }
}

/// The plan for a part of another app's window. Bocka's own app does more: it dresses the whole app,
/// guards every window's close, and takes its plan from the command line (`BockaShell`, `BockaPlanView`,
/// `BockaDelegate`). None of that is right in an app that is not Bocka's, so a host uses these instead,
/// with a model made by `AppModel(plan:select:)`.
public enum BockaHost {
    /// Bocka's mark, for the host's tab of the plan: the same drawing as Bocka's own window.
    public struct Mark: View {
        public init() {}

        public var body: some View { BockaMark() }
    }

    /// The plan's content, in Bocka's own type and colours, and nothing outside its own frame: the
    /// app's appearance, its windows and their title bars stay as the app has them. Its controls (the
    /// sidebar's switch, the search field, the new-item button) are a bar of its own at its top, and
    /// it puts nothing into the window's toolbar and does not name the window.
    public struct PlanView: View {
        private let model: AppModel

        public init(model: AppModel) {
            self.model = model
        }

        public var body: some View {
            // The paper is light whatever the app's look, so everything of the system's own on it has
            // to be drawn for a light ground too. Bocka's own app sets the whole app light; here only
            // the plan's part is the plan's to set. The colour scheme alone reaches the controls
            // SwiftUI draws (a check box, a field) but not what AppKit draws by its own look (the line
            // between two panes was black on a dark system): so the plan's part is a view of its own
            // with the light look set on it, and what it opens as a window of its own (a sheet, the
            // question about an unsaved edit) sets it on that window.
            LightPart(content: ContentView()
                .environmentObject(model)
                .font(Theme.body)
                .foregroundStyle(Color(Theme.ink))
                .tint(Color(Theme.controlTint))
                .environment(\.colorScheme, .light))
        }
    }

    /// The plan's commands as one menu for the app's menu bar, with no keys. Bocka's own menus use
    /// Command-N and Command-1, 2, 3, which an app has for its own "new" and its own tabs, and they
    /// replace the standard New, Undo and Paste groups, which are the app's. Here nothing of the
    /// app's is replaced. The keys that are the plan's alone (Command-Z, Command-F, Command-K,
    /// Option-arrows, Shift-Command-M) work while the focus stands in the plan, through
    /// `installKeys`; see `PlanKeys` for the list.
    public struct PlanMenu: Commands {
        @ObservedObject var model: AppModel

        public init(model: AppModel) {
            self.model = model
        }

        public var body: some Commands {
            CommandMenu("Plan") {
                Button("New Item") {
                    if let parent = model.newItemParent { model.prompt = .newItem(parent: parent) }
                }
                .disabled(!model.isEditable || model.newItemParent == nil)
                Button("New Project...") { model.prompt = .newProject }
                    .disabled(!model.isEditable)
                Divider()
                Button("Open Plan Folder...") { model.chooseFolder() }
                Button("Open a Plan on Another Machine...") { model.prompt = .remotePlan }
                Button("New Plan...") { model.createPlan() }
                Button("Import Plan...") { model.importing = true }
                Divider()
                Button(model.history.undoStack.last.map { "Undo \($0.summary)" } ?? "Undo") { model.undo() }
                    .disabled(model.history.undoStack.isEmpty)
                Button(model.history.redoStack.last.map { "Redo \($0.summary)" } ?? "Redo") { model.redo() }
                    .disabled(model.history.redoStack.isEmpty)
                Divider()
                Button("Ready") { model.sidebar = .ready }
                Button("In Progress") { model.sidebar = .inProgress }
                Button("Needs You") { model.sidebar = .needsYou }
                Button("Search") { model.focusSearch() }
                Button("Command Menu") { model.openPalette() }
                Divider()
                Button("Move Up") { model.moveSelected(by: -1) }
                    .disabled(!model.isEditable || model.selectedItem == nil)
                Button("Move Down") { model.moveSelected(by: 1) }
                    .disabled(!model.isEditable || model.selectedItem == nil)
                Button("Move to...") {
                    if let id = model.selectedItem { model.prompt = .moveTo(id: id) }
                }
                .disabled(!model.isEditable || model.selectedItem == nil)
            }
        }
    }

    public static func selectedItem(_ model: AppModel) -> WorkerItem? {
        guard let id = model.selectedItem, let item = model.store.item(id),
              let address = model.session?.plan.text ?? model.storeURL?.path else { return nil }
        return WorkerItem(item: item, store: address, config: model.config)
    }

    /// A linked item as the open plan holds it in memory: nil when the plan open here is not the one at `store`.
    /// Nothing is read: a plan on another machine is its copy as last read, and says so.
    public static func linkedItem(_ model: AppModel, store: String, id: String) -> LinkedItemLookup? {
        guard (model.session?.plan.text ?? model.storeURL?.path) == store else { return nil }
        guard model.hasStore else { return .unavailable("the plan is still being read") }
        let source: LinkedItemSource = model.session.map { .copy(asOf: $0.lastAnswered, hostAway: model.hostAwayLine != nil) } ?? .plan
        return LinkedItemLookup.find(id, in: model.store, source: source)
    }

    /// The same ID can exist in two plans. Never navigate by ID alone.
    public static func reveal(_ model: AppModel, id: String, store: String) -> Bool {
        guard (model.session?.plan.text ?? model.storeURL?.path) == store,
              model.store.item(id) != nil else { return false }
        model.openInPlace(id)
        return true
    }

    /// The plan's keys: the plain letters (a status letter, Escape) and the command keys that are the
    /// plan's alone (`PlanKeys`). Once for a model. They act only while the focus stands in the plan's
    /// part of its window; every other key is the app's.
    public static func installKeys(_ model: AppModel) {
        KeyMonitor.install(model)
    }

    /// What is not saved in the plan, as one line, or nil when nothing is: for an app that wants to
    /// turn to the plan before `mayLeave` asks about it. An editor that is open counts, whether
    /// anything in it was changed or not: that is when `mayLeave` asks, in Bocka's own window too,
    /// and the two must agree or the app would not turn to the plan before the question.
    public static func unsavedEdits(_ model: AppModel) -> String? {
        model.unsavedQuestion?.text
    }

    /// Whether the plan may be left now, for the app to ask before it closes its window or quits. With
    /// an edit that is not saved the person is asked, as Bocka's own window asks; false means stay.
    public static func mayLeave(_ model: AppModel) -> Bool {
        model.mayDropUnsaved()
    }

    /// When the app quits: the last look is remembered, and what the owner changed in the last seconds
    /// still goes out, a few seconds at most.
    public static func leave(_ model: AppModel) {
        model.rememberLookOnLeaving()
        model.notices.flush(waiting: true)
    }
}

/// The plan's part of another app's window as a view of AppKit's own, with the light look set on it:
/// everything under it is drawn light, whatever the app's and the system's look.
struct LightPart<Content: View>: NSViewRepresentable {
    let content: Content

    func makeNSView(context: Context) -> NSHostingView<Content> {
        let view = NSHostingView(rootView: content)
        view.appearance = NSAppearance(named: .aqua)
        // The part is as large as the app makes it, not as large as its content would like to be.
        view.sizingOptions = []
        return view
    }

    func updateNSView(_ view: NSHostingView<Content>, context: Context) {
        view.rootView = content
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSHostingView<Content>, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 900, height: 600))
    }
}

/// For what the plan opens as a window of its own in another app (a sheet): that window gets the
/// light look. Never the app's window the plan is a part of.
struct LightWindow: NSViewRepresentable {
    let model: AppModel

    final class Marker: NSView {
        weak var model: AppModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window, let model, model.isHosted, let apps = model.planWindow, window !== apps else { return }
            window.appearance = NSAppearance(named: .aqua)
        }
    }

    func makeNSView(context: Context) -> Marker {
        let view = Marker()
        view.model = model
        return view
    }

    func updateNSView(_ view: Marker, context: Context) {}
}

public final class BockaDelegate: NSObject, NSApplicationDelegate {
    static weak var model: AppModel?

    public static func quitReply() -> NSApplication.TerminateReply {
        model?.mayDropUnsaved() == false ? .terminateCancel : .terminateNow
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        Theme.dress()
        if let model = BockaDelegate.model { KeyMonitor.install(model) }
    }

    public func applicationWillTerminate(_ notification: Notification) {
        BockaDelegate.model?.rememberLookOnLeaving()
        // What the owner changed in the last few seconds still goes out, a few seconds at most.
        BockaDelegate.model?.notices.flush(waiting: true)
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        BockaDelegate.quitReply()
    }

    /// SwiftUI owns the window's delegate, so the question is asked where every close comes through:
    /// the red button and Cmd-W both send performClose.
    static func guardWindowClose() {
        Headless.exchange(NSWindow.self, "performClose:", "bocka_performClose:")
    }
}

extension NSWindow {
    @objc func bocka_performClose(_ sender: Any?) {
        if !(self is NSPanel), !isSheet, attachedSheet == nil, BockaDelegate.model?.mayDropUnsaved() == false { return }
        bocka_performClose(sender)
    }
}

/// The menu commands. While a text field has focus, Cmd-Z, Cmd-C and Option-arrows belong to it.
public struct BockaCommands: Commands {
    @ObservedObject var model: AppModel

    public init(model: AppModel) {
        self.model = model
    }

    private var editingText: Bool { NSApp.keyWindow?.firstResponder is NSText }

    private func send(_ action: Selector) { NSApp.sendAction(action, to: nil, from: nil) }

    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Item") {
                if let parent = model.newItemParent { model.prompt = .newItem(parent: parent) }
            }
            .keyboardShortcut("n")
            .disabled(!model.isEditable || model.newItemParent == nil)
            Button("New Project...") { model.prompt = .newProject }
                .disabled(!model.isEditable)
            Divider()
            Button("Open Plan Folder...") { model.chooseFolder() }.keyboardShortcut("o")
            Button("Open a Plan on Another Machine...") { model.prompt = .remotePlan }
            Button("New Plan...") { model.createPlan() }
            Button("Import Plan...") { model.importing = true }
            Menu("Open Recent") {
                ForEach(model.recent, id: \.self) { url in
                    Button(url.path) { model.open(url, remember: true) }
                }
            }
            .disabled(model.recent.isEmpty)
        }
        CommandGroup(replacing: .undoRedo) {
            Button(model.history.undoStack.last.map { "Undo \($0.summary)" } ?? "Undo") {
                if editingText {
                    NSApp.keyWindow?.firstResponder?.undoManager?.undo()
                } else {
                    model.undo()
                }
            }
            .keyboardShortcut("z")
            Button(model.history.redoStack.last.map { "Redo \($0.summary)" } ?? "Redo") {
                if editingText {
                    NSApp.keyWindow?.firstResponder?.undoManager?.redo()
                } else {
                    model.redo()
                }
            }
            .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { send(#selector(NSText.cut(_:))) }.keyboardShortcut("x")
            Button("Copy") {
                if !editingText, let id = model.selectedItem {
                    model.copyID(id)
                } else {
                    send(#selector(NSText.copy(_:)))
                }
            }
            .keyboardShortcut("c")
            Button("Paste") { send(#selector(NSText.paste(_:))) }.keyboardShortcut("v")
            Button("Select All") { send(#selector(NSText.selectAll(_:))) }.keyboardShortcut("a")
        }
        CommandMenu("Go") {
            Button("Ready") { model.sidebar = .ready }.keyboardShortcut("1")
            Button("In Progress") { model.sidebar = .inProgress }.keyboardShortcut("2")
            Button("Needs You") { model.sidebar = .needsYou }.keyboardShortcut("3")
            Divider()
            Button("Search") { model.focusSearch() }.keyboardShortcut("f")
            Button("Command Menu") { model.openPalette() }.keyboardShortcut("k")
        }
        CommandMenu("Item") {
            Button("Move Up") { if !editingText { model.moveSelected(by: -1) } }
                .keyboardShortcut(.upArrow, modifiers: .option)
                .disabled(!model.isEditable || model.selectedItem == nil)
            Button("Move Down") { if !editingText { model.moveSelected(by: 1) } }
                .keyboardShortcut(.downArrow, modifiers: .option)
                .disabled(!model.isEditable || model.selectedItem == nil)
            Button("Move to...") {
                if let id = model.selectedItem { model.prompt = .moveTo(id: id) }
            }
            .keyboardShortcut("m", modifiers: [.command, .shift])
            .disabled(!model.isEditable || model.selectedItem == nil)
        }
    }
}
