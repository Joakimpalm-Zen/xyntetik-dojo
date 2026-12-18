import BockaCore
import CBockaGTK
import Foundation

/// The window's own state, written to a file for a test to read.
///
/// Only when BOCKA_TEST_STATE names the file, which only a test does: one that runs the real window
/// in a private X server, sends it real events and files, and reads here what the window made of
/// them, in place of comparing pictures. It stays for as long as that test does.
///
/// It also keeps the measure of the window's thread: a tick every five milliseconds on the window's
/// own loop, and the longest time between two ticks. A tick that comes late was kept waiting by
/// whatever the loop's thread was doing, so the longest gap is the longest that thread was held: what
/// someone typing into the window, or into a pane beside it in another app's window, would have felt.
/// A test takes the file away to begin a new measure: the window sees it gone and starts over.
final class WindowState {
    static let tickMilliseconds: UInt32 = 5
    /// How often the file is looked at and written, in ticks: ten times a second.
    static let ticksAWrite = 20

    private let file: URL
    private weak var model: LinuxModel?
    /// Nil until the loop's first turn: the time before the loop runs is the app starting, not a
    /// thread that is held.
    private var lastTick: Date?
    private var longestGap: TimeInterval = 0
    private var ticks = 0
    private var written = Data()
    private var timer: UInt32 = 0
    /// Whether the file also says where things are, for a test that clicks them. Asked for apart
    /// (BOCKA_TEST_WHERE=1): finding them looks at every widget of the window, which the test that
    /// measures the window's thread on a large plan must not pay for.
    private let saysWhere: Bool

    init?(model: LinuxModel, environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let path = environment["BOCKA_TEST_STATE"], !path.isEmpty else { return nil }
        file = URL(fileURLWithPath: path)
        self.model = model
        saysWhere = environment["BOCKA_TEST_WHERE"] == "1"
        timer = Gtk.timeout(ms: WindowState.tickMilliseconds) { [weak self] in
            guard let self else { return false }
            self.tick()
            return true
        }
    }

    deinit {
        if timer != 0 { bocka_source_remove(timer) }
    }

    /// The app's windows that are up; whether one that belongs to another (a dialog) is the one the
    /// keys go to now; and what the field with the keys in that dialog holds. A test sends its keys
    /// only when the dialog has them, and sends Return only when the field holds what it typed.
    private static func windows() -> (count: Int, dialogHasTheKeys: Bool, dialogText: String) {
        guard let list = gtk_window_list_toplevels() else { return (0, false, "") }
        defer { g_list_free(list) }
        var count = 0, dialog = false, text = ""
        var at: UnsafeMutablePointer<GList>? = list
        while let entry = at {
            if let data = entry.pointee.data, gtk_widget_get_visible(data.assumingMemoryBound(to: GtkWidget.self)) != 0 {
                count += 1
                let window = data.assumingMemoryBound(to: GtkWindow.self)
                if gtk_window_is_active(window) != 0, gtk_window_get_transient_for(window) != nil {
                    dialog = true
                    // the field itself, or the text inside an entry, which is what holds the focus
                    var widget = gtk_window_get_focus(window)
                    while let w = widget, bocka_is_editable(w) == 0 { widget = gtk_widget_get_parent(w) }
                    if let w = widget, let held = bocka_editable_text(w) { text = String(cString: held) }
                }
            }
            at = entry.pointee.next
        }
        return (count, dialog, text)
    }

    /// What a test clicks, by the names it knows them by: the class each carries and, for a button, its words.
    private static let targets: [(name: String, cssClass: String, label: String, nth: Int32)] = [
        ("row", "bocka-flat-row", "", 0),
        ("currentRow", "bocka-current-row", "", 0),
        ("secondRow", "bocka-flat-row", "", 1),
        ("search", "bocka-search-entry", "", 0),
        ("edit", "bocka-quiet", "Edit", 0),
        ("save", "bocka-primary", "Save", 0),
        ("cancel", "bocka-quiet", "Cancel", 0),
        ("worker", "bocka-quiet", "Start Deshi", 0),
        ("answer", "bocka-answer-row-strong", "", 0),
    ]

    /// The window the plan is in: the app's window that belongs to no other.
    private static func planWindow() -> UnsafeMutablePointer<GtkWindow>? {
        guard let list = gtk_window_list_toplevels() else { return nil }
        defer { g_list_free(list) }
        var at: UnsafeMutablePointer<GList>? = list
        while let entry = at {
            if let data = entry.pointee.data {
                let window = data.assumingMemoryBound(to: GtkWindow.self)
                if gtk_widget_get_visible(data.assumingMemoryBound(to: GtkWidget.self)) != 0, gtk_window_get_transient_for(window) == nil {
                    return window
                }
            }
            at = entry.pointee.next
        }
        return nil
    }

    /// Where the middle of each thing a test clicks is, of those that are on the screen now.
    private static func places(in window: UnsafeMutablePointer<GtkWindow>) -> [String: [Double]] {
        var found: [String: [Double]] = [:]
        let root = UnsafeMutableRawPointer(window).assumingMemoryBound(to: GtkWidget.self)
        for target in targets {
            var x = 0.0, y = 0.0
            if bocka_test_find(root, target.cssClass, target.label, target.nth, &x, &y) != 0 {
                found[target.name] = [x.rounded(), y.rounded()]
            }
        }
        return found
    }

    private func tick() {
        let now = Date()
        if let lastTick { longestGap = max(longestGap, now.timeIntervalSince(lastTick)) }
        lastTick = now
        ticks += 1
        guard ticks % WindowState.ticksAWrite == 0 else { return }
        if !written.isEmpty, !FileManager.default.fileExists(atPath: file.path) {
            // taken away: a new measure begins here
            longestGap = 0
            written = Data()
        }
        guard let model else { return }
        let selected = model.selectedItem
        let windows = WindowState.windows()
        var extra: [String: Any] = [:]
        if saysWhere, let window = WindowState.planWindow() {
            extra["where"] = WindowState.places(in: window)
            // what the field with the keys in the plan's window holds: the search field, a field of the editor
            if let held = bocka_test_focus_text(window) {
                extra["focusText"] = String(cString: held)
                g_free(held)
            }
        }
        var state: [String: Any] = [
            "plan": model.hasStore ? model.store.name : "",
            "items": model.store.items.count,
            "selected": selected ?? "",
            "title": selected.flatMap { model.store.item($0)?.title } ?? "",
            "editing": model.unsavedQuestion != nil,
            "line": model.busyLine ?? model.fetchLine ?? "",
            "message": model.message ?? "",
            "query": model.query,
            "readsTaken": model.readsTaken,
            // the app's windows: more than one while a dialog of the plan's is open
            "windows": windows.count,
            "dialogHasTheKeys": windows.dialogHasTheKeys,
            "dialogText": windows.dialogText,
            "ownChanges": model.ownChanges,
            "changeUnderWay": model.changeUnderWay,
            "longestGapMs": (longestGap * 1000).rounded(),
        ]
        state.merge(extra) { _, new in new }
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != written else { return }
        written = data
        try? data.write(to: file, options: .atomic)
    }
}
