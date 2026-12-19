import BockaCore
import CBockaGTK
import Foundation

/// The plan's part of a window: its controls and its content, as two widgets, with everything
/// that keeps them in step with the model. It has no window of its own. Bocka's own window puts the
/// controls in its header bar and the content below; another app packs them where it shows the plan.
final class PlanPart {
    let model: LinuxModel

    /// The window the plan is shown in, its own or another app's: dialogs open over it.
    private var win: UnsafeMutablePointer<GtkWidget>!
    private var wPtr: UnsafeMutablePointer<GtkWindow>!

    /// The plan's controls: the sidebar switch, the menu, the search field, the new-item button.
    private(set) var bar: UnsafeMutablePointer<GtkWidget>!
    /// The mark and the name, for a window that is all Bocka.
    private(set) var brand: UnsafeMutablePointer<GtkWidget>!
    /// Sidebar, lists, the open item and the lines at the foot.
    private(set) var content: UnsafeMutablePointer<GtkWidget>!

    // Header bar widgets
    private var sidebarToggleBtn: UnsafeMutablePointer<GtkWidget>!
    private var searchBox: UnsafeMutablePointer<GtkWidget>!
    private var searchEntry: UnsafeMutablePointer<GtkWidget>!
    private var searchClearBtn: UnsafeMutablePointer<GtkWidget>!
    private var newItemBtn: UnsafeMutablePointer<GtkWidget>!
    private var syncingSearch = false

    // Main layout containers
    private var mainHost: UnsafeMutablePointer<GtkWidget>!
    private var planScroll: UnsafeMutablePointer<GtkWidget>!
    private var outerPaned: UnsafeMutablePointer<GtkWidget>!
    private var innerPaned: UnsafeMutablePointer<GtkWidget>!
    private var sidebarWrap: UnsafeMutablePointer<GtkWidget>!
    private var sidebarScroll: UnsafeMutablePointer<GtkWidget>!
    private var sidebarRows: UnsafeMutablePointer<GtkWidget>!
    private var footerLabel: UnsafeMutablePointer<GtkWidget>!
    private var contentHost: UnsafeMutablePointer<GtkWidget>!
    private var detailHost: UnsafeMutablePointer<GtkWidget>!

    // Bottom bars
    private var conflictBar: UnsafeMutablePointer<GtkWidget>!
    private var conflictLabel: UnsafeMutablePointer<GtkWidget>!
    private var statusBar: UnsafeMutablePointer<GtkWidget>!
    private var statusLabel: UnsafeMutablePointer<GtkWidget>!

    // Overlay palette
    private var palette: CommandPaletteView!

    private var showingPlan = false
    private var lastContentSidebar: SidebarEntry?
    private var lastContentQuery = ""
    private var lastDetailItem: String?
    private var lastDetailEditor = false

    init(model: LinuxModel = LinuxModel()) {
        self.model = model
    }

    /// Builds the two widgets for a window. Once, before `start`.
    func build(in window: UnsafeMutablePointer<GtkWidget>) {
        win = window
        wPtr = UnsafeMutableRawPointer(window).assumingMemoryBound(to: GtkWindow.self)
        buildBar()
        buildBody()
        wireModel()
    }

    /// Shows what the model holds. After the widgets are where their window wants them.
    func start() {
        refreshRoot()
    }

    /// The last look is remembered and what the owner changed in the last seconds still goes out.
    func leave() {
        model.rememberLookOnLeaving()
        model.notices.flush(waiting: true)
    }

    // MARK: - Header bar

    private func buildBar() {
        // Start controls: sidebar toggle, plan menu, search box, new item (+)
        let startBox = Gtk.hbox(spacing: 8)

        let sbIcon = bocka_sidebar_icon_new("sidebar", 16)!
        sidebarToggleBtn = Gtk.childButton(sbIcon, style: "bocka-icon-btn", tooltip: "Toggle sidebar") { [weak self] in
            guard let self else { return }
            self.model.sidebarVisible.toggle()
            gtk_widget_set_visible(self.sidebarWrap, self.model.sidebarVisible ? 1 : 0)
        }
        Gtk.append(startBox, sidebarToggleBtn)

        let menuBtn = Gtk.button("\u{2630}", style: "bocka-icon-btn", tooltip: "Plan & Edit menu")
        Gtk.onPopoverButton(menuBtn) { [weak self] pop in
            self?.buildAppMenu(pop)
        }
        Gtk.append(startBox, menuBtn)

        // Search box
        searchBox = Gtk.hbox(spacing: 4)
        bocka_widget_add_class(searchBox, "bocka-search-box")
        gtk_widget_set_size_request(searchBox, 240, -1)
        let mag = bocka_sidebar_icon_new("search", 13)!
        gtk_widget_set_valign(mag, GTK_ALIGN_CENTER)
        Gtk.append(searchBox, mag)

        searchEntry = Gtk.entry(placeholder: "ID, title or text", classes: ["bocka-search-entry"])
        gtk_widget_set_hexpand(searchEntry, 1)
        Gtk.onEntryChanged(searchEntry) { [weak self] text in
            guard let self, !self.syncingSearch else { return }
            gtk_widget_set_visible(self.searchClearBtn, text.isEmpty ? 0 : 1)
            self.model.setQuery(text)
        }
        Gtk.onKeyPressed(searchEntry, capture: true) { [weak self] keyval, _, _ in
            guard let self else { return false }
            if keyval == GdkKey.escape && !self.model.query.isEmpty {
                self.setSearchText("")
                self.model.setQuery("")
                return true
            }
            return false
        }
        Gtk.append(searchBox, searchEntry)

        searchClearBtn = Gtk.button("\u{00D7}", style: "bocka-icon-btn", tooltip: "Clear the search") { [weak self] in
            self?.setSearchText("")
            self?.model.setQuery("")
        }
        gtk_widget_set_visible(searchClearBtn, 0)
        Gtk.append(searchBox, searchClearBtn)
        Gtk.append(startBox, searchBox)

        let plusIcon = bocka_sidebar_icon_new("plus", 15)!
        newItemBtn = Gtk.childButton(plusIcon, style: "bocka-icon-btn", tooltip: "New item (Ctrl+N)") { [weak self] in
            guard let self, let parent = self.model.newItemParent else { return }
            PromptDialog.show(prompt: .newItem(parent: parent), model: self.model, parent: self.wPtr)
        }
        Gtk.append(startBox, newItemBtn)
        bar = startBox

        // End: Bocka mark + brand name (matching macOS detail-pane title)
        let brandBox = Gtk.hbox(spacing: 8)
        Gtk.setMargins(brandBox, end: 8)
        let mark = bocka_mark_new(20, 1.0)!
        gtk_widget_set_valign(mark, GTK_ALIGN_CENTER)
        Gtk.append(brandBox, mark)
        Gtk.append(brandBox, Gtk.label("Xyntetik Bocka", classes: ["bocka-brand"]))
        brand = brandBox
    }

    private func buildAppMenu(_ popover: UnsafeMutablePointer<GtkWidget>) {
        Gtk.popoverMenu(popover) { [weak self] box in
            guard let self else { return }
            if self.model.hasStore {
                Gtk.menuItem(box, popover, title: "New Item\t(Ctrl+N)",
                             enabled: self.model.isEditable && self.model.newItemParent != nil) {
                    if let p = self.model.newItemParent {
                        PromptDialog.show(prompt: .newItem(parent: p), model: self.model, parent: self.wPtr)
                    }
                }
                Gtk.menuItem(box, popover, title: "New Project...", enabled: self.model.isEditable) {
                    PromptDialog.show(prompt: .newProject, model: self.model, parent: self.wPtr)
                }
                Gtk.menuSeparator(box)
            }
            Gtk.menuItem(box, popover, title: "Open Plan Folder...\t(Ctrl+O)") { self.chooseFolder() }
            Gtk.menuItem(box, popover, title: "Open a Plan on Another Machine...") {
                PromptDialog.show(prompt: .remotePlan, model: self.model, parent: self.wPtr)
            }
            Gtk.menuItem(box, popover, title: "New Plan...") { self.createPlan() }
            Gtk.menuItem(box, popover, title: "Import Plan...") { ImportDialog.show(model: self.model, parent: self.wPtr) }

            let recent = self.model.recent
            if !recent.isEmpty {
                Gtk.menuSeparator(box)
                let home = FileManager.default.homeDirectoryForCurrentUser.path
                for url in recent.prefix(5) {
                    let display = url.path.replacingOccurrences(of: home, with: "~")
                    Gtk.menuItem(box, popover, title: "Recent: \(display)") { self.model.open(url, remember: true) }
                }
            }

            if self.model.hasStore {
                Gtk.menuSeparator(box)
                let undoTitle = self.model.history.undoStack.last.map { "Undo \($0.summary)" } ?? "Undo"
                let redoTitle = self.model.history.redoStack.last.map { "Redo \($0.summary)" } ?? "Redo"
                Gtk.menuItem(box, popover, title: "\(undoTitle)\t(Ctrl+Z)", enabled: !self.model.history.undoStack.isEmpty) {
                    self.model.undo()
                }
                Gtk.menuItem(box, popover, title: "\(redoTitle)\t(Ctrl+Shift+Z)", enabled: !self.model.history.redoStack.isEmpty) {
                    self.model.redo()
                }
                Gtk.menuSeparator(box)
                Gtk.menuItem(box, popover, title: "Reload from Disk\t(Ctrl+R)") { self.model.reloadFromDisk() }
                Gtk.menuItem(box, popover, title: "Command Menu\t(Ctrl+K)") { self.model.openPalette() }
            }
        }
    }

    // MARK: - Main body & 3-pane split view

    private func buildBody() {
        let overlay = gtk_overlay_new()!
        let ovPtr = OpaquePointer(overlay)

        let rootCol = Gtk.vbox(spacing: 0)
        gtk_widget_set_hexpand(rootCol, 1)
        gtk_widget_set_vexpand(rootCol, 1)

        mainHost = Gtk.vbox(spacing: 0)
        gtk_widget_set_hexpand(mainHost, 1)
        gtk_widget_set_vexpand(mainHost, 1)
        // The columns have their own vertical scrolling. Keep the detail controls reachable
        // horizontally when a narrow window cannot accommodate all three columns.
        planScroll = Gtk.scrolled(mainHost, hPolicy: GTK_POLICY_AUTOMATIC, vPolicy: GTK_POLICY_NEVER)
        Gtk.append(rootCol, planScroll)

        // Pre-build 3-pane plan structure (attached when hasStore == true)
        buildPlanPanes()

        // Conflict bar (coral)
        conflictBar = Gtk.hbox(spacing: 10)
        bocka_widget_add_class(conflictBar, "bocka-conflict-bar")
        conflictLabel = Gtk.label("", classes: ["bocka-caption-ink"], ellipsize: true)
        gtk_widget_set_hexpand(conflictLabel, 1)
        Gtk.append(conflictBar, conflictLabel)
        Gtk.append(conflictBar, Gtk.button("Show in Files", style: "bocka-quiet") { [weak self] in
            if let url = self?.model.firstConflictURL { bocka_open_in_files(url.path) }
        })
        gtk_widget_set_visible(conflictBar, 0)
        Gtk.append(rootCol, conflictBar)

        // Status line
        statusBar = Gtk.hbox(spacing: 6)
        bocka_widget_add_class(statusBar, "bocka-status-bar")
        statusLabel = Gtk.label("", classes: ["bocka-caption"], ellipsize: true)
        gtk_widget_set_hexpand(statusLabel, 1)
        Gtk.append(statusBar, statusLabel)
        gtk_widget_set_visible(statusBar, 0)
        Gtk.append(rootCol, statusBar)

        gtk_overlay_set_child(ovPtr, rootCol)

        // Command palette overlay
        palette = CommandPaletteView(model: model)
        gtk_overlay_add_overlay(ovPtr, palette.root)

        content = overlay
    }

    private func buildPlanPanes() {
        outerPaned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        let op = OpaquePointer(outerPaned)
        bocka_widget_add_class(outerPaned, "bocka-paned")
        gtk_widget_set_hexpand(outerPaned, 1)
        gtk_widget_set_vexpand(outerPaned, 1)
        gtk_paned_set_position(op, 220)
        gtk_paned_set_resize_start_child(op, 0)
        gtk_paned_set_shrink_start_child(op, 0)
        gtk_paned_set_shrink_end_child(op, 0)

        // Sidebar column
        sidebarWrap = Gtk.vbox(spacing: 0)
        bocka_widget_add_class(sidebarWrap, "bocka-sidebar")
        gtk_widget_set_size_request(sidebarWrap, 190, -1)

        sidebarRows = Gtk.vbox(spacing: 2)
        Gtk.setAllMargins(sidebarRows, 8)
        sidebarScroll = Gtk.scrolled(sidebarRows)
        Gtk.append(sidebarWrap, sidebarScroll)

        footerLabel = Gtk.label("", classes: ["bocka-footer"], ellipsize: true)
        Gtk.append(sidebarWrap, footerLabel)
        gtk_paned_set_start_child(op, sidebarWrap)

        // Inner paned: Content | Detail
        innerPaned = gtk_paned_new(GTK_ORIENTATION_HORIZONTAL)!
        let ip = OpaquePointer(innerPaned)
        bocka_widget_add_class(innerPaned, "bocka-paned")
        gtk_widget_set_hexpand(innerPaned, 1)
        gtk_widget_set_vexpand(innerPaned, 1)
        gtk_paned_set_position(ip, 520)
        gtk_paned_set_shrink_start_child(ip, 0)
        gtk_paned_set_shrink_end_child(ip, 0)

        contentHost = Gtk.vbox(spacing: 0)
        bocka_widget_add_class(contentHost, "bocka-content")
        gtk_widget_set_size_request(contentHost, 360, -1)
        gtk_paned_set_start_child(ip, contentHost)

        detailHost = Gtk.vbox(spacing: 0)
        bocka_widget_add_class(detailHost, "bocka-detail")
        gtk_widget_set_size_request(detailHost, 280, -1)
        gtk_paned_set_end_child(ip, detailHost)

        gtk_paned_set_end_child(op, innerPaned)

        // Keep outerPaned referenced so we can swap between WelcomeView and PlanView cleanly
        g_object_ref_sink(outerPaned)
    }

    // MARK: - Model callbacks

    private func wireModel() {
        model.onChange = { [weak self] scope in
            guard let self else { return }
            if scope.contains(.root) {
                self.refreshRoot()
                return
            }
            if scope.contains(.topbar) { self.refreshTopBar() }
            if scope.contains(.sidebar) { self.refreshSidebar() }
            if scope.contains(.content) { self.refreshContent() }
            if scope.contains(.detail) { self.refreshDetail() }
            if scope.contains(.bars) { self.refreshBars() }
            if scope.contains(.palette) { self.palette.refresh() }
        }
        model.onOpenPrompt = { [weak self] prompt in
            guard let self else { return }
            PromptDialog.show(prompt: prompt, model: self.model, parent: self.wPtr)
        }
        model.onOpenImport = { [weak self] in
            guard let self else { return }
            ImportDialog.show(model: self.model, parent: self.wPtr)
        }
        model.onFocusSearch = { [weak self] in
            guard let self else { return }
            gtk_widget_grab_focus(self.searchEntry)
        }
        model.onCopyClipboard = { [weak self] text in
            guard let self else { return }
            bocka_set_clipboard(self.win, text)
        }
        model.onConfirmUnsaved = { [weak self] q, onDiscard in
            guard let self else { return }
            let heading = q.ids.count == 1 ? "An edit is not saved" : "\(q.ids.count) edits are not saved"
            Gtk.alertUnsaved(parent: self.wPtr, heading: heading, body: q.text) { choice in
                switch choice {
                case 0: self.model.reviewFirstUnsaved()
                case 1: onDiscard()
                default: break
                }
            }
        }
    }

    // MARK: - Refresh helpers

    private func setSearchText(_ text: String) {
        syncingSearch = true
        Gtk.setText(searchEntry, text)
        gtk_widget_set_visible(searchClearBtn, text.isEmpty ? 0 : 1)
        syncingSearch = false
    }

    private func refreshRoot() {
        lastContentSidebar = nil
        lastContentQuery = ""
        lastDetailItem = nil
        lastDetailEditor = false
        if model.hasStore {
            if !showingPlan {
                bocka_box_clear(mainHost)
                Gtk.append(mainHost, outerPaned)
                showingPlan = true
            }
            gtk_widget_set_visible(sidebarWrap, model.sidebarVisible ? 1 : 0)
            refreshTopBar()
            refreshSidebar()
            refreshContent()
            refreshDetail()
            refreshBars()
            palette.refresh()
        } else {
            showingPlan = false
            bocka_box_clear(mainHost)
            let welcome = WelcomeBuilder.build(
                model: model,
                onChooseFolder: { [weak self] in self?.chooseFolder() },
                onCreatePlan: { [weak self] in self?.createPlan() },
                onImport: { [weak self] in
                    guard let self else { return }
                    ImportDialog.show(model: self.model, parent: self.wPtr)
                },
                onOpenRemote: { [weak self] in
                    guard let self else { return }
                    PromptDialog.show(prompt: .remotePlan, model: self.model, parent: self.wPtr)
                }
            )
            Gtk.append(mainHost, welcome)
            refreshTopBar()
            refreshBars()
        }
    }

    private func refreshTopBar() {
        let has = model.hasStore
        gtk_widget_set_visible(sidebarToggleBtn, has ? 1 : 0)
        gtk_widget_set_visible(searchBox, has ? 1 : 0)
        gtk_widget_set_visible(newItemBtn, (has && model.isEditable) ? 1 : 0)
        gtk_widget_set_sensitive(newItemBtn, model.newItemParent != nil ? 1 : 0)
        if Gtk.getText(searchEntry) != model.query {
            setSearchText(model.query)
        }
    }

    private func refreshSidebar() {
        guard model.hasStore else { return }
        let savedScroll = bocka_scrolled_get_vscroll(sidebarScroll)
        SidebarBuilder.build(into: sidebarRows, footerLabel: footerLabel, model: model)
        if savedScroll > 0, let sc = sidebarScroll {
            g_object_ref(sc)
            Gtk.idle {
                bocka_scrolled_set_vscroll(sc, savedScroll)
                g_object_unref(sc)
            }
        }
    }

    private func refreshContent() {
        guard model.hasStore else { return }
        let sameView = (lastContentSidebar == model.sidebar && lastContentQuery == model.query)
        let savedScroll = (sameView && model.scrollTarget == nil)
            ? gtk_widget_get_first_child(contentHost).map { bocka_scrolled_get_vscroll($0) } ?? 0
            : 0
        lastContentSidebar = model.sidebar
        lastContentQuery = model.query

        ContentBuilder.build(into: contentHost, model: model, parentWindow: wPtr)

        if savedScroll > 0, let sc = gtk_widget_get_first_child(contentHost) {
            g_object_ref(sc)
            Gtk.idle {
                bocka_scrolled_set_vscroll(sc, savedScroll)
                g_object_unref(sc)
            }
        }
    }

    private func refreshDetail() {
        guard model.hasStore else { return }
        let editingNow = model.selectedItem.map { model.hasDraft($0) } ?? false
        let sameDetail = (lastDetailItem == model.selectedItem && lastDetailEditor == editingNow)
        let savedScroll = sameDetail
            ? gtk_widget_get_first_child(detailHost).map { bocka_scrolled_get_vscroll($0) } ?? 0
            : 0
        lastDetailItem = model.selectedItem
        lastDetailEditor = editingNow

        DetailBuilder.build(into: detailHost, model: model, parentWindow: wPtr)

        if !sameDetail, let adjust = gtk_scrolled_window_get_hadjustment(OpaquePointer(planScroll)) {
            gtk_adjustment_set_value(adjust, model.selectedItem == nil ? 0 : gtk_adjustment_get_upper(adjust))
        }

        if savedScroll > 0, let sc = gtk_widget_get_first_child(detailHost) {
            g_object_ref(sc)
            Gtk.idle {
                bocka_scrolled_set_vscroll(sc, savedScroll)
                g_object_unref(sc)
            }
        }
    }

    private func refreshBars() {
        if let banner = model.conflictBanner {
            bocka_label_set_text(conflictLabel, banner)
            gtk_widget_set_tooltip_text(conflictLabel, banner)
            gtk_widget_set_visible(conflictBar, 1)
        } else {
            gtk_widget_set_visible(conflictBar, 0)
        }

        bocka_widget_remove_class(statusLabel, "bocka-error")
        bocka_widget_remove_class(statusLabel, "bocka-caption-ink")
        bocka_widget_remove_class(statusLabel, "bocka-muted")

        if let busy = model.busyLine {
            bocka_label_set_text(statusLabel, busy)
            gtk_widget_set_tooltip_text(statusLabel, busy)
            bocka_widget_add_class(statusLabel, "bocka-caption-ink")
            gtk_widget_set_visible(statusBar, 1)
        } else if let reason = model.planBanner {
            bocka_label_set_text(statusLabel, reason)
            gtk_widget_set_tooltip_text(statusLabel, reason)
            bocka_widget_add_class(statusLabel, "bocka-error")
            gtk_widget_set_visible(statusBar, 1)
        } else if let msg = model.message, model.hasStore {
            bocka_label_set_text(statusLabel, msg)
            gtk_widget_set_tooltip_text(statusLabel, msg)
            bocka_widget_add_class(statusLabel, "bocka-error")
            gtk_widget_set_visible(statusBar, 1)
        } else if let notice = model.notice {
            bocka_label_set_text(statusLabel, notice)
            gtk_widget_set_tooltip_text(statusLabel, notice)
            bocka_widget_add_class(statusLabel, "bocka-caption-ink")
            gtk_widget_set_visible(statusBar, 1)
        } else if model.store.isTrial {
            let txt = "Trial copy. Changes here do not reach your plan."
            bocka_label_set_text(statusLabel, txt)
            gtk_widget_set_tooltip_text(statusLabel, nil)
            bocka_widget_add_class(statusLabel, "bocka-muted")
            gtk_widget_set_visible(statusBar, 1)
        } else {
            gtk_widget_set_visible(statusBar, 0)
        }
    }

    // MARK: - Folder pickers

    func chooseCheckout(title: String, initial: String?, chosen: @escaping (String) -> Void) {
        Gtk.pickFolder(parent: wPtr, title: title, initial: initial, chosen)
    }

    private func chooseFolder() {
        Gtk.pickFolder(parent: wPtr, title: "Choose a plan folder") { [weak self] path in
            self?.model.open(URL(fileURLWithPath: path), remember: true)
        }
    }

    private func createPlan() {
        Gtk.pickFolder(parent: wPtr, title: "Choose or create an empty folder for the new plan") { [weak self] path in
            self?.model.createPlan(at: URL(fileURLWithPath: path))
        }
    }

    // MARK: - Keyboard shortcuts

    /// The plan's keys, taken on their way to whatever has the focus under `widget`. Bocka's own
    /// window gives its whole window; another app gives the plan's two widgets, so that a key typed
    /// into the rest of its window is never the plan's.
    func installShortcuts(on widget: UnsafeMutablePointer<GtkWidget>) {
        Gtk.onKeyPressed(widget, capture: true) { [weak self] keyval, _, state in
            guard let self else { return false }
            let ctrl = (state & GdkKey.controlMask) != 0
            let shift = (state & GdkKey.shiftMask) != 0
            let alt = (state & GdkKey.altMask) != 0
            let focus = gtk_window_get_focus(self.wPtr)
            let inText = bocka_widget_is_text_input(focus) != 0
            let inPopover = bocka_widget_in_popover(focus) != 0

            // Normalize ASCII letter
            let lower: UInt32 = (keyval >= 0x41 && keyval <= 0x5A) ? keyval + 32 : keyval

            // Ctrl+K toggles command palette from anywhere
            if ctrl && !alt && lower == 0x6b { // 'k'
                if self.model.paletteOpen { self.model.closePalette() } else { self.model.openPalette() }
                return true
            }

            if self.model.paletteOpen {
                if keyval == GdkKey.escape {
                    self.model.closePalette()
                    return true
                }
                return false
            }

            if ctrl && !alt {
                switch lower {
                case 0x6f: // Ctrl+O
                    self.chooseFolder()
                    return true
                case 0x6e: // Ctrl+N
                    if self.model.isEditable, let parent = self.model.newItemParent {
                        PromptDialog.show(prompt: .newItem(parent: parent), model: self.model, parent: self.wPtr)
                    }
                    return true
                case 0x66: // Ctrl+F
                    if self.model.hasStore { self.model.focusSearch() }
                    return true
                case 0x72: // Ctrl+R
                    if self.model.hasStore { self.model.reloadFromDisk() }
                    return true
                case 0x73: // Ctrl+S (save open editor)
                    if let id = self.model.selectedItem, self.model.hasDraft(id) {
                        self.model.saveItemEditor(id)
                        return true
                    }
                    if let nd = self.model.noteDraft {
                        self.model.saveNote(nd.name, title: nd.title, body: nd.body, base: nd.base)
                        return true
                    }
                    return false
                case GdkKey.key1:
                    if self.model.hasStore { self.model.selectSidebar(.ready); return true }
                case GdkKey.key2:
                    if self.model.hasStore { self.model.selectSidebar(.inProgress); return true }
                case GdkKey.key3:
                    if self.model.hasStore { self.model.selectSidebar(.needsYou); return true }
                case 0x6d where shift: // Ctrl+Shift+M
                    if self.model.isEditable, let id = self.model.selectedItem {
                        PromptDialog.show(prompt: .moveTo(id: id), model: self.model, parent: self.wPtr)
                        return true
                    }
                case 0x7a where !inText: // Ctrl+Z / Ctrl+Shift+Z
                    if shift { self.model.redo() } else { self.model.undo() }
                    return true
                case 0x63 where !inText: // Ctrl+C copies ID when no text label selection is active
                    if bocka_label_has_selection(focus) != 0 { return false }
                    if let id = self.model.selectedItem {
                        self.model.copyID(id)
                        return true
                    }
                default:
                    break
                }
            }

            if keyval == GdkKey.f5 && self.model.hasStore {
                self.model.reloadFromDisk()
                return true
            }

            if alt && !ctrl && !inText {
                if keyval == GdkKey.up && self.model.isEditable && self.model.selectedItem != nil {
                    self.model.moveSelected(by: -1)
                    return true
                }
                if keyval == GdkKey.down && self.model.isEditable && self.model.selectedItem != nil {
                    self.model.moveSelected(by: 1)
                    return true
                }
            }

            // Plain keys (no modifiers, not in text input or popover)
            if !ctrl && !alt && !shift && !inText && !inPopover {
                if keyval == GdkKey.escape {
                    return self.model.escapeKey()
                }
                if let id = self.model.selectedItem, self.model.outlineProject != nil, !self.model.isSearching {
                    if keyval == GdkKey.right && !self.model.outlineChildren(of: id).isEmpty && !self.model.expanded.contains(id) {
                        self.model.toggle(id)
                        return true
                    }
                    if keyval == GdkKey.left && self.model.expanded.contains(id) {
                        self.model.toggle(id)
                        return true
                    }
                }
                if lower >= 0x61 && lower <= 0x7a, let scalar = UnicodeScalar(lower) {
                    return self.model.statusKey(String(scalar))
                }
            }

            return false
        }
    }
}
