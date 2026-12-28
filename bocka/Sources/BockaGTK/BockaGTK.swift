import BockaCore
import CBockaGTK
import Foundation

/// Bocka's own window, for its own program: runs until the window is closed, and gives the exit code.
public enum BockaOwnWindow {
    public static func run() -> Int32 {
        setlinebuf(stdout)
        bocka_dispatch_attach()
        let window = OwnWindow()
        return withExtendedLifetime(window) { window.run() }
    }
}

/// The plan for another app's window: two widgets the app packs where it shows the plan.
///
/// The widgets cross as untyped pointers to `GtkWidget`. Each package reaches GTK through a module
/// map of its own, and the same C type is two types to Swift; the pointer is the same pointer.
///
/// The app calls `bocka_dispatch_attach`'s part itself by making this on its main thread, after GTK
/// is up and before its window is shown.
public final class BockaPlanPart {
    private let part: PlanPart

    /// - Parameters:
    ///   - window: the app's `GtkWindow`. The plan's dialogs open over it.
    ///   - plan: the plan to show: a folder, or the address of a plan on another machine. Nil for the
    ///     plan `bocka use` chose, and the page that offers to open one when none is chosen.
    ///   - select: an item to open first.
    ///
    /// What Bocka's own program reads from its command line (`--store`, `--select`, `--shot` and the
    /// rest) is not read here: the command line is the app's, and the app says what it wants shown.
    public init(window: UnsafeMutableRawPointer, plan: String? = nil, select: String? = nil,
                liveFile: URL? = nil, transport: PushTransport? = nil) {
        bocka_dispatch_attach()
        LinuxTheme.apply()
        var options = LaunchOptions()
        options.storeFlag = plan
        options.selectID = select
        options.liveFile = liveFile
        part = PlanPart(model: LinuxModel(launch: options))
        part.model.notices.transport = transport
        part.build(in: window.assumingMemoryBound(to: GtkWidget.self))
        // In a window that is not Bocka's, the plan's two widgets carry Bocka's paper and ink themselves.
        bocka_widget_add_class(part.bar, "bocka-part")
        bocka_widget_add_class(part.content, "bocka-part")
        // The plan's keys are taken only on their way to something inside the plan's own widgets.
        part.installShortcuts(on: part.bar)
        part.installShortcuts(on: part.content)
        // So the focus has to come to the plan when the plan is clicked, also where nothing in it
        // takes the focus by itself: an empty stretch of a list, a heading. In Bocka's own window
        // this is not needed, since there every key of the window is the plan's.
        gtk_widget_set_focusable(part.content, 1)
        let content = part.content!
        let window = window.assumingMemoryBound(to: GtkWindow.self)
        // The press is only seen here, never taken: what was clicked still gets its click.
        Gtk.onPressSeen(content) {
            let focus = gtk_window_get_focus(window)
            if focus == nil || (focus != content && gtk_widget_is_ancestor(focus, content) == 0) {
                gtk_widget_grab_focus(content)
            }
        }
        part.start()
    }

    public func selectedItem() -> WorkerItem? {
        let model = part.model
        guard let id = model.selectedItem, let item = model.store.item(id),
              let address = model.session?.plan.text ?? model.storeURL?.path else { return nil }
        return WorkerItem(item: item, store: address, config: model.config)
    }

    /// A linked item as the open plan holds it in memory: nil when the plan open here is not the one at `store`.
    /// Nothing is read: a plan on another machine is its copy as last read, and says so.
    public func linkedItem(store: String, id: String) -> LinkedItemLookup? {
        let model = part.model
        guard (model.session?.plan.text ?? model.storeURL?.path) == store else { return nil }
        guard model.hasStore else { return .unavailable("the plan is still being read") }
        let source: LinkedItemSource = model.session.map { .copy(asOf: $0.lastAnswered, hostAway: model.hostAwayLine != nil) } ?? .plan
        return LinkedItemLookup.find(id, in: model.store, source: source)
    }

    /// The same ID can exist in two plans. Never navigate by ID alone.
    public func reveal(id: String, store: String) -> Bool {
        let model = part.model
        guard (model.session?.plan.text ?? model.storeURL?.path) == store,
              model.store.item(id) != nil else { return false }
        model.openInPlace(id)
        return true
    }

    public func addWorkerButton(_ action: @escaping () -> Void) {
        Gtk.append(part.bar, Gtk.button("Start Deshi", tooltip: "Choose a checkout for the selected item", action: action))
    }

    public func chooseCheckout(title: String, initial: String?, chosen: @escaping (String) -> Void) {
        part.chooseCheckout(title: title, initial: initial, chosen: chosen)
    }

    /// Gives the plan the keys, for when the app turns to it: nothing else in the window has them then.
    public func takeFocus() {
        gtk_widget_grab_focus(part.content)
    }

    /// Bocka's mark, `size` pixels square, for the app's tab of the plan: a new widget each time.
    public func mark(size: Int32) -> UnsafeMutableRawPointer? {
        bocka_mark_new(size, 1.0).map { UnsafeMutableRawPointer($0) }
    }

    /// The plan's controls: the sidebar switch, the menu, the search field, the new-item button.
    public var bar: UnsafeMutableRawPointer { UnsafeMutableRawPointer(part.bar) }

    /// Sidebar, lists, the open item and the lines at the foot.
    public var content: UnsafeMutableRawPointer { UnsafeMutableRawPointer(part.content) }

    /// What to ask before the app closes or leaves the plan, when an edit is not saved: nil when
    /// nothing is unsaved.
    public var unsavedEdits: String? { part.model.unsavedQuestion?.text }

    /// When the app closes: the last look is remembered, and what the owner changed in the last
    /// seconds still goes out.
    public func leave() {
        part.model.rememberLookOnLeaving()
        part.model.notices.cancel()
    }
}
