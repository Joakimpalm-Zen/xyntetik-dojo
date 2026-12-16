import BockaCore
import CBockaGTK
import Foundation

/// Bocka's own window: an application, one window that is all plan, the plan's controls in its header
/// bar. Everything the plan is made of is `PlanPart`'s.
final class OwnWindow {
    let app: UnsafeMutablePointer<GtkApplication>
    let part: PlanPart
    private var model: LinuxModel { part.model }

    private var win: UnsafeMutablePointer<GtkWidget>!
    private var wPtr: UnsafeMutablePointer<GtkWindow>!
    private var forceClosing = false
    private var shotExitCode: Int32 = 0

    init(model: LinuxModel = LinuxModel()) {
        part = PlanPart(model: model)
        let unique: Int32 = (model.isShotMode || model.launch.storeFlag != nil) ? 0 : 1
        self.app = bocka_app_new("com.xyntetik.bocka", unique)!
    }

    func run() -> Int32 {
        Gtk.onActivate(app) { [weak self] in
            self?.activate()
        }
        Gtk.onShutdown(app) { [weak self] in
            self?.part.leave()
        }
        let status = bocka_app_run(app)
        g_object_unref(app)
        return model.isShotMode ? shotExitCode : status
    }

    private func activate() {
        if let existing = win {
            gtk_window_present(UnsafeMutableRawPointer(existing).assumingMemoryBound(to: GtkWindow.self))
            return
        }

        LinuxTheme.apply()
        gtk_window_set_default_icon_name("com.xyntetik.bocka")

        win = gtk_application_window_new(app)!
        wPtr = UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self)
        bocka_widget_add_class(win, "bocka")
        gtk_window_set_title(wPtr, "Xyntetik Bocka")
        gtk_window_set_default_size(wPtr, model.launch.shotWidth, model.launch.shotHeight)
        gtk_widget_set_size_request(win, 960, 560)

        part.build(in: win)

        let hb = gtk_header_bar_new()!
        let hbPtr = OpaquePointer(hb)
        gtk_header_bar_set_show_title_buttons(hbPtr, 1)
        // Empty center title widget so GNOME does not print a duplicate title
        gtk_header_bar_set_title_widget(hbPtr, Gtk.hbox(spacing: 0))
        gtk_header_bar_pack_start(hbPtr, part.bar)
        gtk_header_bar_pack_end(hbPtr, part.brand)
        gtk_window_set_titlebar(wPtr, hb)
        gtk_window_set_child(wPtr, part.content)
        part.installShortcuts(on: win)

        Gtk.onWindowClose(wPtr) { [weak self] in
            guard let self else { return false }
            if self.forceClosing { return false }
            guard let q = self.model.unsavedQuestion else { return false }
            let heading = q.ids.count == 1 ? "An edit is not saved" : "\(q.ids.count) edits are not saved"
            Gtk.alertUnsaved(parent: self.wPtr, heading: heading, body: q.text) { choice in
                switch choice {
                case 0:
                    self.model.reviewFirstUnsaved()
                case 1:
                    self.model.discardAllDrafts()
                    self.forceClosing = true
                    gtk_window_close(self.wPtr)
                default:
                    break
                }
            }
            return true
        }

        part.start()
        gtk_window_present(wPtr)

        if let shotPath = model.launch.shotPath {
            Gtk.timeout(ms: 450) { [weak self] in
                guard let self else { return false }
                let ok = bocka_screenshot(self.win, shotPath) != 0
                if ok {
                    print("wrote \(shotPath)")
                    self.shotExitCode = 0
                } else {
                    fputs("failed to write screenshot: \(shotPath)\n", stderr)
                    self.shotExitCode = 1
                }
                self.forceClosing = true
                g_application_quit(UnsafeMutableRawPointer(self.app).assumingMemoryBound(to: GApplication.self))
                return false
            }
        }
    }
}
