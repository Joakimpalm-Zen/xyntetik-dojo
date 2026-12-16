import BockaCore
import CBockaGTK
import Foundation

// MARK: - Welcome View

enum WelcomeBuilder {
    static func build(model: LinuxModel, onChooseFolder: @escaping () -> Void,
                      onCreatePlan: @escaping () -> Void, onImport: @escaping () -> Void,
                      onOpenRemote: @escaping () -> Void) -> UnsafeMutablePointer<GtkWidget> {
        let outer = Gtk.vbox(spacing: 22)
        gtk_widget_set_halign(outer, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(outer, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(outer, 1)
        gtk_widget_set_vexpand(outer, 1)
        Gtk.setAllMargins(outer, 32)

        // Mark + Wordmark
        let hero = Gtk.vbox(spacing: 8)
        gtk_widget_set_halign(hero, GTK_ALIGN_CENTER)
        let mark = bocka_mark_new(96, 1.0)!
        gtk_widget_set_halign(mark, GTK_ALIGN_CENTER)
        Gtk.append(hero, mark)

        let wm = Gtk.hbox(spacing: 0)
        gtk_widget_set_halign(wm, GTK_ALIGN_CENTER)
        Gtk.append(wm, Gtk.label("x", classes: ["bocka-wordmark-x"]))
        Gtk.append(wm, Gtk.label("yntetik", classes: ["bocka-wordmark-rest"]))
        Gtk.append(hero, wm)

        let sub = Gtk.label("Bocka", classes: ["bocka-wordmark-sub"], xalign: 0.5)
        gtk_widget_set_halign(sub, GTK_ALIGN_CENTER)
        Gtk.append(hero, sub)

        let desc = Gtk.label("Your plan lives in a folder you choose. Pick one that is backed up, such as a synced folder.",
                             classes: ["bocka-muted"], wrap: true, xalign: 0.5)
        gtk_widget_set_size_request(desc, 420, -1)
        gtk_widget_set_halign(desc, GTK_ALIGN_CENTER)
        Gtk.append(hero, desc)
        Gtk.append(outer, hero)

        // A plan on another machine is on its way: how far, and nothing else to choose meanwhile.
        if let fetching = model.fetchLine {
            let line = Gtk.label(fetching, classes: ["bocka-muted"], wrap: true, xalign: 0.5)
            gtk_widget_set_size_request(line, 420, -1)
            gtk_widget_set_halign(line, GTK_ALIGN_CENTER)
            Gtk.append(outer, line)
            return outer
        }

        // Three choice cards
        let cards = Gtk.vbox(spacing: 10)
        gtk_widget_set_size_request(cards, 420, -1)
        gtk_widget_set_halign(cards, GTK_ALIGN_CENTER)

        func addChoice(_ title: String, _ detail: String, action: @escaping () -> Void) {
            let inner = Gtk.vbox(spacing: 2)
            Gtk.append(inner, Gtk.label(title, classes: ["bocka-bold"]))
            Gtk.append(inner, Gtk.label(detail, classes: ["bocka-caption"]))
            let btn = Gtk.childButton(inner, style: "bocka-welcome-card", action: action)
            Gtk.append(cards, btn)
        }

        addChoice("Open a plan folder", "A folder that already holds a plan.", action: onChooseFolder)
        addChoice("Create a new plan", "Starts empty, in an empty folder.", action: onCreatePlan)
        addChoice("Import a plan file", "Makes a plan from a Markdown plan file.", action: onImport)
        addChoice("Open a plan on another machine", "A plan folder that another machine holds, over ssh.", action: onOpenRemote)
        Gtk.append(outer, cards)

        // Recent folders
        let recent = model.recent
        if !recent.isEmpty {
            let rBox = Gtk.vbox(spacing: 4)
            gtk_widget_set_size_request(rBox, 420, -1)
            gtk_widget_set_halign(rBox, GTK_ALIGN_CENTER)
            Gtk.append(rBox, Gtk.label("Recent", classes: ["bocka-muted"]))
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            for url in recent {
                let display = url.path.replacingOccurrences(of: home, with: "~")
                let btn = Gtk.button(display, style: "bocka-link") {
                    model.open(url, remember: true)
                }
                gtk_widget_set_halign(btn, GTK_ALIGN_START)
                Gtk.append(rBox, btn)
            }
            Gtk.append(outer, rBox)
        }

        if let msg = model.message {
            let err = Gtk.label(msg, classes: ["bocka-error"], wrap: true, xalign: 0.5)
            gtk_widget_set_size_request(err, 420, -1)
            gtk_widget_set_halign(err, GTK_ALIGN_CENTER)
            Gtk.append(outer, err)
        }

        return outer
    }
}

// MARK: - Command Palette Overlay (Ctrl+K)

final class CommandPaletteView {
    let root: UnsafeMutablePointer<GtkWidget>
    private let entry: UnsafeMutablePointer<GtkWidget>
    private let listBox: UnsafeMutablePointer<GtkWidget>
    private weak var model: LinuxModel?
    private var syncing = false

    init(model: LinuxModel) {
        self.model = model
        root = Gtk.vbox(spacing: 0)
        bocka_widget_add_class(root, "bocka-palette-backdrop")
        gtk_widget_set_hexpand(root, 1)
        gtk_widget_set_vexpand(root, 1)
        gtk_widget_set_visible(root, 0)

        let card = Gtk.vbox(spacing: 0)
        bocka_widget_add_class(card, "bocka-palette-card")
        gtk_widget_set_halign(card, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(card, GTK_ALIGN_START)
        gtk_widget_set_size_request(card, 560, -1)
        Gtk.setMargins(card, top: 68)

        entry = Gtk.entry(placeholder: "Type an action, an ID or some text", classes: ["bocka-palette-entry"])
        Gtk.append(card, entry)

        let line = Gtk.hbox(spacing: 0)
        bocka_widget_add_class(line, "bocka-hairline")
        Gtk.append(card, line)

        listBox = Gtk.vbox(spacing: 2)
        Gtk.setAllMargins(listBox, 6)
        Gtk.append(card, listBox)

        Gtk.append(root, card)

        // Click on backdrop outside card closes palette
        Gtk.onClick(root, button: 1) { [weak self] _, _, _, _ in
            self?.model?.closePalette()
        }
        // Absorb clicks on card so backdrop doesn't close it
        Gtk.onClick(card, button: 1) { _, _, _, _ in }

        Gtk.onEntryChanged(entry) { [weak self] text in
            guard let self, !self.syncing, let model = self.model else { return }
            model.paletteQuery = text
            self.rebuildRows()
        }

        Gtk.onKeyPressed(entry, capture: true) { [weak self] keyval, _, _ in
            guard let self, let model = self.model else { return false }
            switch keyval {
            case GdkKey.down:
                model.movePalette(by: 1)
                return true
            case GdkKey.up:
                model.movePalette(by: -1)
                return true
            case GdkKey.returnKey, GdkKey.kpEnter:
                model.runPalette()
                return true
            case GdkKey.escape:
                model.closePalette()
                return true
            default:
                return false
            }
        }
    }

    func refresh() {
        guard let model else { return }
        let wasVisible = gtk_widget_get_visible(root) != 0
        gtk_widget_set_visible(root, model.paletteOpen ? 1 : 0)
        guard model.paletteOpen else { return }
        if !wasVisible {
            syncing = true
            Gtk.setText(entry, model.paletteQuery)
            syncing = false
            gtk_widget_grab_focus(entry)
        }
        rebuildRows()
    }

    private func rebuildRows() {
        guard let model else { return }
        bocka_box_clear(listBox)
        let entries = model.paletteEntries
        if entries.isEmpty {
            let lbl = Gtk.label("Nothing found", classes: ["bocka-muted"])
            Gtk.setAllMargins(lbl, 10)
            Gtk.append(listBox, lbl)
            return
        }
        for (idx, item) in entries.enumerated() {
            let row = Gtk.hbox(spacing: 6)
            bocka_widget_add_class(row, "bocka-flat-row")
            if idx == model.paletteIndex { bocka_widget_add_class(row, "selected") }
            if let detail = item.detail {
                Gtk.append(row, Gtk.label(detail, classes: ["bocka-mono-muted"]))
            }
            let title = Gtk.label(item.title, ellipsize: true)
            gtk_widget_set_hexpand(title, 1)
            Gtk.append(row, title)
            if let key = item.key {
                Gtk.append(row, Gtk.label(key, classes: ["bocka-mono-caption", "bocka-muted"]))
            }
            Gtk.onClick(row, button: 1) { [weak model] _, _, _, _ in
                model?.runPalette(item)
            }
            Gtk.append(listBox, row)
        }
    }
}

// MARK: - Modal Prompt Dialog

enum PromptDialog {
    static func show(prompt: Prompt, model: LinuxModel, parent: UnsafeMutablePointer<GtkWindow>?) {
        let labels: (title: String, field: String, action: String)
        var asksForTitle = false
        switch prompt {
        case .statusNote(let id, let status):
            labels = ("\(id): \(status.rawValue)", status == .partial ? "The open remainder" : "The reason or reopen trigger", "Set")
        case .newItem(let parent):
            labels = ("New item under \(parent)", "Title", "Create")
        case .moveTo(let id):
            labels = ("Move \(id) to...", "Parent ID", "Move")
        case .hold(let id):
            labels = ("Put \(id) on hold", "The reason", "Hold")
        case .answer(let id):
            labels = ("Answer \(id)", model.store.item(id)?.ownerDecision ?? "Your answer", "Answer")
        case .discuss(let id):
            labels = ("Discuss \(id)", "A comment, if you have one", "Discuss")
        case .problem(let id):
            labels = ("Problem with \(id)", "What went wrong", "Report")
        case .newProject:
            labels = ("New project", "ID: 1 to 3 capital letters", "Create")
            asksForTitle = true
        case .remotePlan:
            labels = ("Open a plan on another machine", "ssh://user@host/path/to/plan", "Open")
        }

        let win = gtk_window_new()!
        let w = UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self)
        bocka_widget_add_class(win, "bocka-dialog")
        gtk_window_set_title(w, labels.title)
        gtk_window_set_modal(w, 1)
        gtk_window_set_resizable(w, 0)
        if let parent { gtk_window_set_transient_for(w, parent) }

        let col = Gtk.vbox(spacing: 12)
        Gtk.setAllMargins(col, 16)
        Gtk.append(col, Gtk.label(labels.title, classes: ["bocka-heading"]))

        let firstEntry = Gtk.entry(placeholder: labels.field, text: model.prefill(prompt))
        gtk_widget_set_size_request(firstEntry, 380, -1)
        Gtk.append(col, firstEntry)

        var secondEntry: UnsafeMutablePointer<GtkWidget>?
        if asksForTitle {
            let s = Gtk.entry(placeholder: "Title")
            gtk_widget_set_size_request(s, 380, -1)
            Gtk.append(col, s)
            secondEntry = s
        }

        let submit: () -> Void = {
            let t1 = Gtk.getText(firstEntry)
            let t2 = secondEntry.map(Gtk.getText) ?? ""
            gtk_window_close(w)
            model.answer(prompt, with: t1, second: t2)
        }

        Gtk.onEntryActivate(firstEntry) { _ in submit() }
        if let s = secondEntry { Gtk.onEntryActivate(s) { _ in submit() } }

        let btns = Gtk.hbox(spacing: 8)
        Gtk.append(btns, Gtk.spacer())
        Gtk.append(btns, Gtk.button("Cancel", style: "bocka-quiet") { gtk_window_close(w) })
        Gtk.append(btns, Gtk.button(labels.action, style: "bocka-primary", action: submit))
        Gtk.append(col, btns)

        Gtk.onKeyPressed(win, capture: true) { keyval, _, _ in
            if keyval == GdkKey.escape {
                gtk_window_close(w)
                return true
            }
            return false
        }

        gtk_window_set_child(w, col)
        gtk_window_present(w)
        gtk_widget_grab_focus(firstEntry)
    }
}

// MARK: - Import Plan Dialog

final class ImportDialog {
    private let win: UnsafeMutablePointer<GtkWidget>
    private let wPtr: UnsafeMutablePointer<GtkWindow>
    private let model: LinuxModel

    private var planURL: URL?
    private var archiveURL: URL?
    private var destURL: URL?
    private var passed = false

    private let planLbl: UnsafeMutablePointer<GtkWidget>
    private let archiveLbl: UnsafeMutablePointer<GtkWidget>
    private let destLbl: UnsafeMutablePointer<GtkWidget>
    private let outcomeBox: UnsafeMutablePointer<GtkWidget>
    private let failLbl: UnsafeMutablePointer<GtkWidget>
    private let actionBox: UnsafeMutablePointer<GtkWidget>
    private var chooseButtons: [UnsafeMutablePointer<GtkWidget>] = []

    static func show(model: LinuxModel, parent: UnsafeMutablePointer<GtkWindow>?) {
        let dlg = ImportDialog(model: model, parent: parent)
        dlg.present()
    }

    private init(model: LinuxModel, parent: UnsafeMutablePointer<GtkWindow>?) {
        self.model = model
        win = gtk_window_new()!
        wPtr = UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self)
        bocka_widget_add_class(win, "bocka-dialog")
        gtk_window_set_title(wPtr, "Import a plan file")
        gtk_window_set_modal(wPtr, 1)
        gtk_window_set_resizable(wPtr, 0)
        if let parent { gtk_window_set_transient_for(wPtr, parent) }

        planLbl = Gtk.label("Not chosen", classes: ["bocka-caption"], ellipsize: true)
        archiveLbl = Gtk.label("Not chosen", classes: ["bocka-caption"], ellipsize: true)
        destLbl = Gtk.label("Not chosen", classes: ["bocka-caption"], ellipsize: true)
        outcomeBox = Gtk.vbox(spacing: 4)
        failLbl = Gtk.label("", classes: ["bocka-caption", "bocka-error"], wrap: true)
        gtk_widget_set_visible(failLbl, 0)
        actionBox = Gtk.hbox(spacing: 8)

        let col = Gtk.vbox(spacing: 12)
        Gtk.setAllMargins(col, 16)
        gtk_widget_set_size_request(col, 500, -1)
        Gtk.append(col, Gtk.label("Import a plan file", classes: ["bocka-heading"]))

        func addRow(_ title: String, _ pathLbl: UnsafeMutablePointer<GtkWidget>, choose: @escaping () -> Void) {
            let r = Gtk.hbox(spacing: 10)
            let v = Gtk.vbox(spacing: 2)
            gtk_widget_set_hexpand(v, 1)
            Gtk.append(v, Gtk.label(title))
            Gtk.append(v, pathLbl)
            Gtk.append(r, v)
            let btn = Gtk.button("Choose...", style: "bocka-quiet", action: choose)
            chooseButtons.append(btn)
            Gtk.append(r, btn)
            Gtk.append(col, r)
        }

        addRow("Plan file", planLbl) { [self] in
            Gtk.pickFile(parent: self.wPtr, title: "Choose the plan file") { [self] path in
                self.planURL = URL(fileURLWithPath: path)
                bocka_label_set_text(self.planLbl, path)
                self.rebuildActions()
            }
        }
        addRow("Archive folder (optional)", archiveLbl) { [self] in
            Gtk.pickFolder(parent: self.wPtr, title: "Choose the plan's archive folder") { [self] path in
                self.archiveURL = URL(fileURLWithPath: path)
                bocka_label_set_text(self.archiveLbl, path)
            }
        }
        addRow("Empty destination folder", destLbl) { [self] in
            Gtk.pickFolder(parent: self.wPtr, title: "Choose or create an empty folder for the imported plan") { [self] path in
                self.destURL = URL(fileURLWithPath: path)
                bocka_label_set_text(self.destLbl, path)
                self.rebuildActions()
            }
        }

        Gtk.append(col, outcomeBox)
        Gtk.append(col, failLbl)
        Gtk.append(col, actionBox)

        Gtk.onKeyPressed(win, capture: true) { [self] keyval, _, _ in
            if keyval == GdkKey.escape {
                gtk_window_close(wPtr)
                return true
            }
            return false
        }

        rebuildActions()
        gtk_window_set_child(wPtr, col)
    }

    private func present() {
        gtk_window_present(wPtr)
    }

    private func rebuildActions() {
        bocka_box_clear(actionBox)
        for b in chooseButtons { gtk_widget_set_sensitive(b, passed ? 0 : 1) }
        Gtk.append(actionBox, Gtk.spacer())
        Gtk.append(actionBox, Gtk.button(passed ? "Close" : "Cancel", style: "bocka-quiet") { [self] in
            gtk_window_close(wPtr)
        })
        if passed {
            Gtk.append(actionBox, Gtk.button("Open the plan", style: "bocka-primary") { [self] in
                let dest = destURL
                gtk_window_close(wPtr)
                if let dest { model.open(dest, remember: true) }
            })
        } else {
            Gtk.append(actionBox, Gtk.button("Import", style: "bocka-primary", enabled: planURL != nil && destURL != nil) { [self] in
                runImport()
            })
        }
    }

    private func runImport() {
        guard let plan = planURL, let dest = destURL else { return }
        bocka_box_clear(outcomeBox)
        gtk_widget_set_visible(failLbl, 0)
        do {
            let outcome = try ImportOutcome.run(plan: plan, archive: archiveURL, out: dest, readOnly: false, requireEmpty: true)
            for line in outcome.summary {
                Gtk.append(outcomeBox, Gtk.label(line, classes: ["bocka-caption"], wrap: true, selectable: true))
            }
            passed = outcome.accounting.passed
            if !passed {
                bocka_label_set_text(failLbl, "The spans do not reproduce the source. Read the report before using this plan.")
                gtk_widget_set_visible(failLbl, 1)
            }
        } catch {
            bocka_label_set_text(failLbl, "\(error)")
            gtk_widget_set_visible(failLbl, 1)
        }
        rebuildActions()
    }
}

// MARK: - Full-size Picture Viewer Window

enum PictureWindow {
    static func show(path: String, caption: String, transientFor parent: UnsafeMutablePointer<GtkWindow>?) {
        var w: Int32 = 0
        var h: Int32 = 0
        guard let tex = bocka_texture_from_file(path, &w, &h) else { return }

        let win = gtk_window_new()!
        let wPtr = UnsafeMutableRawPointer(win).assumingMemoryBound(to: GtkWindow.self)
        bocka_widget_add_class(win, "bocka-picture")
        let title = caption.isEmpty ? (path as NSString).lastPathComponent : caption
        gtk_window_set_title(wPtr, title)
        if let parent { gtk_window_set_transient_for(wPtr, parent) }

        let fw = Double(max(w, 1)), fh = Double(max(h, 1))
        let fit = min(1.0, 1280.0 / fw, 820.0 / fh)
        let dw = max(Int32(fw * fit), 260)
        let dh = max(Int32(fh * fit), 180)
        gtk_window_set_default_size(wPtr, dw, dh)

        guard let pic = bocka_picture_from_texture(tex) else { return }
        gtk_window_set_child(wPtr, pic)

        Gtk.onKeyPressed(win, capture: true) { keyval, _, state in
            let ctrl = (state & GdkKey.controlMask) != 0
            if keyval == GdkKey.escape || (ctrl && (keyval == 0x77 || keyval == 0x57)) {
                gtk_window_close(wPtr)
                return true
            }
            return false
        }

        gtk_window_present(wPtr)
    }
}
