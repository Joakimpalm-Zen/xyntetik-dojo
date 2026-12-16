import BockaGTK
import CBockaGTK
import Foundation

// A stand-in for an app that shows the plan as one part of its own window. Only for the check that
// sends real clicks and keys (Tests/gtk/window_click_check.py): it is never installed.
//
//     bocka-part-host <plan folder>
//
// The window is the app's own: a header bar, a strip with two tabs, and under it either the plan
// (its bar above its content, as the library hands them over) or a page of the app's own with one
// field. It does with the plan what the library asks of an app: gives it the keys when it turns to
// it, asks it for unsaved edits before it closes and stays open when there are some, and tells it
// when it leaves. HOST_STATE names a file where it writes what it shows, what its own field holds,
// how often it refused to close, and where its own tabs, field and close button are.

final class Call {
    let run: () -> Int32
    init(_ run: @escaping () -> Int32) { self.run = run }
}

func context(_ run: @escaping () -> Int32) -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(Call(run)).toOpaque()
}

let fire: BockaVoidFn = { pointer in _ = Unmanaged<Call>.fromOpaque(pointer!).takeUnretainedValue().run() }
let ask: BockaBoolReturnFn = { pointer in Unmanaged<Call>.fromOpaque(pointer!).takeUnretainedValue().run() }
let free: BockaFreeFn = { pointer in Unmanaged<Call>.fromOpaque(pointer!).release() }

func cast<T>(_ widget: UnsafeMutablePointer<GtkWidget>, to type: T.Type) -> UnsafeMutablePointer<T> {
    UnsafeMutableRawPointer(widget).assumingMemoryBound(to: type)
}

final class Host {
    let folder: String
    let stateFile: String?
    var window: UnsafeMutablePointer<GtkWidget>!
    var stack: UnsafeMutablePointer<GtkWidget>!
    var field: UnsafeMutablePointer<GtkWidget>!
    var plan: BockaPlanPart!
    var shown = "plan"
    var refusedToClose = 0
    var written = Data()

    init(folder: String) {
        self.folder = folder
        stateFile = ProcessInfo.processInfo.environment["HOST_STATE"].flatMap { $0.isEmpty ? nil : $0 }
    }

    func show(_ page: String) {
        shown = page
        gtk_stack_set_visible_child_name(OpaquePointer(stack), page)
        if page == "plan" { plan.takeFocus() }
    }

    func activate(_ app: UnsafeMutablePointer<GtkApplication>) {
        window = gtk_application_window_new(app)!
        let asWindow = cast(window, to: GtkWindow.self)
        bocka_widget_add_class(window, "host")
        gtk_window_set_title(asWindow, "A host")
        gtk_window_set_default_size(asWindow, 1280, 800)
        gtk_window_set_titlebar(asWindow, gtk_header_bar_new()!)

        let column = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        let strip = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 6)!
        let planTab = gtk_toggle_button_new_with_label("The plan")!
        let otherTab = gtk_toggle_button_new_with_label("Something else")!
        for tab in [planTab, otherTab] {
            bocka_widget_add_class(tab, "host-tab")
            gtk_widget_set_focus_on_click(tab, 0)
            gtk_box_append(cast(strip, to: GtkBox.self), tab)
        }
        gtk_toggle_button_set_group(cast(otherTab, to: GtkToggleButton.self), cast(planTab, to: GtkToggleButton.self))
        gtk_toggle_button_set_active(cast(planTab, to: GtkToggleButton.self), 1)
        gtk_box_append(cast(column, to: GtkBox.self), strip)

        stack = gtk_stack_new()!
        gtk_widget_set_vexpand(stack, 1)
        gtk_box_append(cast(column, to: GtkBox.self), stack)

        plan = BockaPlanPart(window: UnsafeMutableRawPointer(window), plan: folder)
        let page = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        let bar = plan.bar.assumingMemoryBound(to: GtkWidget.self), content = plan.content.assumingMemoryBound(to: GtkWidget.self)
        gtk_box_append(cast(page, to: GtkBox.self), bar)
        gtk_widget_set_vexpand(content, 1)
        gtk_box_append(cast(page, to: GtkBox.self), content)
        gtk_stack_add_named(OpaquePointer(stack), page, "plan")

        let other = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0)!
        field = gtk_entry_new()!
        bocka_widget_add_class(field, "host-field")
        gtk_box_append(cast(other, to: GtkBox.self), field)
        gtk_stack_add_named(OpaquePointer(stack), other, "other")

        bocka_on_clicked(planTab, context { [unowned self] in self.show("plan"); return 0 }, fire, free)
        bocka_on_clicked(otherTab, context { [unowned self] in
            self.show("other")
            gtk_widget_grab_focus(self.field)
            return 0
        }, fire, free)
        // The app asks the plan before it closes, and stays open on an unsaved edit, turned to the plan.
        bocka_window_on_close(asWindow, context { [unowned self] in
            guard self.plan.unsavedEdits != nil else {
                self.plan.leave()
                return 0
            }
            self.refusedToClose += 1
            gtk_toggle_button_set_active(cast(planTab, to: GtkToggleButton.self), 1)
            self.show("plan")
            return 1
        }, ask, free)

        gtk_window_set_child(asWindow, column)
        gtk_window_present(asWindow)
        // A newly mapped button has no click target until GTK lays it out.
        let pending = gtk_button_new_with_label("Pending layout")!
        gtk_box_append(cast(strip, to: GtkBox.self), pending)
        if gtk_widget_get_width(pending) == 0 || gtk_widget_get_height(pending) == 0 {
            precondition(place("", "Pending layout") == nil, "reported a click before layout")
        }
        gtk_box_remove(cast(strip, to: GtkBox.self), pending)
        show("plan")
        if stateFile != nil {
            _ = bocka_timeout_add(100, context { [unowned self] in self.write(); return 1 }, ask, free)
        }
    }

    func place(_ cssClass: String, _ label: String) -> [Double]? {
        var x = 0.0, y = 0.0
        return bocka_test_find(window, cssClass, label, 0, &x, &y) != 0 ? [x.rounded(), y.rounded()] : nil
    }

    func write() {
        guard let stateFile else { return }
        var places: [String: [Double]] = [:]
        places["planTab"] = place("host-tab", "The plan")
        places["otherTab"] = place("host-tab", "Something else")
        places["field"] = place("host-field", "")
        places["close"] = place("close", "")
        let state: [String: Any] = [
            "shown": shown,
            "fieldText": bocka_editable_text(field).map { String(cString: $0) } ?? "",
            "refusedToClose": refusedToClose,
            "unsaved": plan.unsavedEdits ?? "",
            "where": places,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != written else { return }
        written = data
        try? data.write(to: URL(fileURLWithPath: stateFile), options: .atomic)
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("usage: bocka-part-host <plan folder>\n", stderr)
    exit(2)
}
setlinebuf(stdout)
let host = Host(folder: CommandLine.arguments[1])
let app = bocka_app_new("com.xyntetik.bocka.parthost", 0)!
bocka_app_on_activate(app, context { host.activate(app); return 0 }, fire, free)
let status = bocka_app_run(app)
exit(status)
