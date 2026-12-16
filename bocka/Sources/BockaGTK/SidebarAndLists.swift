import BockaCore
import CBockaGTK
import Foundation

// MARK: - Sidebar View

enum SidebarBuilder {
    static func build(into container: UnsafeMutablePointer<GtkWidget>, footerLabel: UnsafeMutablePointer<GtkWidget>, model: LinuxModel) {
        bocka_box_clear(container)

        func addNav(_ title: String, icon: String, count: Int, entry: SidebarEntry) {
            let row = Gtk.hbox(spacing: 7)
            let ic = bocka_sidebar_icon_new(icon, 16)!
            gtk_widget_set_valign(ic, GTK_ALIGN_CENTER)
            Gtk.append(row, ic)
            let lbl = Gtk.label(title, ellipsize: true)
            gtk_widget_set_hexpand(lbl, 1)
            Gtk.append(row, lbl)
            let cnt = Gtk.label("\(count)", classes: ["bocka-muted"])
            Gtk.append(row, cnt)
            let btn = sidebarRowButton(row, selected: model.sidebar == entry) {
                model.selectSidebar(entry)
            }
            Gtk.append(container, btn)
        }

        addNav("Ready", icon: "ready", count: model.ready.pickOrder.count, entry: .ready)
        addNav("In progress", icon: "inProgress", count: model.claims.count, entry: .inProgress)
        addNav("Needs you", icon: "needsYou", count: model.requests.count, entry: .needsYou)

        // Projects header
        let projHeader = Gtk.hbox(spacing: 4)
        Gtk.setMargins(projHeader, top: 12, bottom: 2, start: 8, end: 4)
        let projTitle = Gtk.label("Projects", classes: ["bocka-section-header"])
        gtk_widget_set_hexpand(projTitle, 1)
        Gtk.append(projHeader, projTitle)
        if model.isEditable {
            let plusIcon = bocka_sidebar_icon_new("plus", 14)!
            let addBtn = Gtk.childButton(plusIcon, style: "bocka-icon-btn", tooltip: "New project") {
                model.onOpenPrompt?(.newProject)
            }
            Gtk.append(projHeader, addBtn)
        }
        Gtk.append(container, projHeader)

        for project in model.store.projects {
            let reviewed = model.store.reviewedCount(project: project.id)
            let row = Gtk.hbox(spacing: 6)
            let lbl = Gtk.label(project.title, ellipsize: true)
            gtk_widget_set_hexpand(lbl, 1)
            Gtk.append(row, lbl)
            Gtk.append(row, Gtk.label("\(model.store.openCount(project: project.id))", classes: ["bocka-muted"]))

            let pid = project.id
            let btn = sidebarRowButton(row, selected: model.sidebar == .project(pid), tooltip: "Reviewed \(reviewed.reviewed) of \(reviewed.total)") {
                model.selectSidebar(.project(pid))
            }
            if model.isEditable {
                Gtk.enableDropTarget(btn, onMotion: { _, _, _, _ in
                    guard let dragged = model.dragging else { return 0 }
                    return DropPlan.plan(model.store, dragged: dragged, target: pid, zone: .into) != nil ? 2 : 0
                }, onDrop: { text, _, _, _, _ in
                    model.drop(text, on: pid, zone: .into, payload: text)
                })
            }
            Gtk.append(container, btn)
        }

        // Completed mirror
        let finished = model.store.projects.filter { model.store.closedCount(project: $0.id) > 0 }
        if !finished.isEmpty {
            let hdr = Gtk.label("Completed", classes: ["bocka-section-header"])
            Gtk.setMargins(hdr, top: 12, bottom: 2, start: 8, end: 4)
            Gtk.append(container, hdr)
            for project in finished {
                let done = model.store.doneCount(project: project.id)
                let closed = model.store.closedCount(project: project.id)
                let row = Gtk.hbox(spacing: 6)
                let lbl = Gtk.label(project.title, ellipsize: true)
                gtk_widget_set_hexpand(lbl, 1)
                Gtk.append(row, lbl)
                Gtk.append(row, Gtk.label("\(done)", classes: ["bocka-muted"]))
                let pid = project.id
                let tip = "\(done) done of \(closed) closed (declined, deferred and killed show by status)"
                let btn = sidebarRowButton(row, selected: model.sidebar == .completed(pid), tooltip: tip) {
                    model.selectSidebar(.completed(pid))
                }
                Gtk.append(container, btn)
            }
        }

        // Notes section
        if !model.store.notes.isEmpty {
            let notesRow = Gtk.hbox(spacing: 4)
            let chev = bocka_sidebar_icon_new(model.notesOpen ? "chevron-down" : "chevron-right", 10)!
            gtk_widget_set_valign(chev, GTK_ALIGN_CENTER)
            Gtk.append(notesRow, chev)
            Gtk.append(notesRow, Gtk.label("Notes", classes: ["bocka-section-header"]))
            Gtk.append(notesRow, Gtk.label("\(model.store.notes.count)", classes: ["bocka-caption"]))
            let notesBtn = Gtk.childButton(notesRow, style: "bocka-plain", tooltip: model.notesOpen ? "Hide the notes" : "Show the notes") {
                model.toggleNotesOpen()
            }
            Gtk.setMargins(notesBtn, top: 12, bottom: 2, start: 8, end: 4)
            Gtk.append(container, notesBtn)

            for note in model.sidebarNotes {
                let row = Gtk.hbox(spacing: 6)
                let lbl = Gtk.label(note.title, ellipsize: true)
                gtk_widget_set_hexpand(lbl, 1)
                Gtk.append(row, lbl)
                let name = note.name
                let btn = sidebarRowButton(row, selected: model.sidebar == .note(name), tooltip: note.title) {
                    model.selectSidebar(.note(name))
                }
                Gtk.append(container, btn)
            }
        }

        // Update store path footer
        bocka_label_set_text(footerLabel, model.footerName)
        gtk_widget_set_tooltip_text(footerLabel, model.footerPath)
    }

    private static func sidebarRowButton(_ child: UnsafeMutablePointer<GtkWidget>, selected: Bool,
                                         tooltip: String? = nil, action: @escaping () -> Void) -> UnsafeMutablePointer<GtkWidget> {
        let btn = Gtk.childButton(child, style: "bocka-sidebar-row", tooltip: tooltip, action: action)
        if selected { bocka_widget_add_class(btn, "selected") }
        return btn
    }
}

// MARK: - Content Column Builder (NoProjects / Note / Ready / InProgress / NeedsYou / Outline)

enum ContentBuilder {
    static func build(into host: UnsafeMutablePointer<GtkWidget>, model: LinuxModel,
                      parentWindow: UnsafeMutablePointer<GtkWindow>?) {
        bocka_box_clear(host)

        if model.store.projects.isEmpty {
            Gtk.append(host, buildNoProjects(model: model))
        } else if let note = model.selectedNote, !model.isSearching {
            Gtk.append(host, buildNoteView(note: note, model: model, parentWindow: parentWindow))
        } else if model.sidebar == .ready, !model.isSearching {
            Gtk.append(host, buildReadyView(model: model))
        } else if model.sidebar == .inProgress, !model.isSearching {
            Gtk.append(host, buildInProgressView(model: model))
        } else if model.sidebar == .needsYou, !model.isSearching {
            Gtk.append(host, buildNeedsYouView(model: model, parentWindow: parentWindow))
        } else {
            Gtk.append(host, buildOutlineView(model: model))
        }
    }

    // MARK: No Projects

    private static func buildNoProjects(model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let box = Gtk.vbox(spacing: 10)
        gtk_widget_set_halign(box, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(box, 1)
        gtk_widget_set_vexpand(box, 1)
        let mark = bocka_mark_new(40, 0.6)!
        gtk_widget_set_halign(mark, GTK_ALIGN_CENTER)
        Gtk.append(box, mark)
        let h = Gtk.label("No projects yet", classes: ["bocka-heading"], xalign: 0.5)
        gtk_widget_set_halign(h, GTK_ALIGN_CENTER)
        Gtk.append(box, h)
        let sub = Gtk.label("A project holds the segments, stories and tasks of one piece of work.", classes: ["bocka-muted"], wrap: true, xalign: 0.5)
        gtk_widget_set_halign(sub, GTK_ALIGN_CENTER)
        Gtk.append(box, sub)
        if model.isEditable {
            let btn = Gtk.button("New Project...", style: "bocka-primary") {
                model.onOpenPrompt?(.newProject)
            }
            gtk_widget_set_halign(btn, GTK_ALIGN_CENTER)
            Gtk.append(box, btn)
        }
        return box
    }

    // MARK: Ready View

    private static func buildReadyView(model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let list = model.ready
        if list.count == 0 { return Gtk.emptyPane("Nothing is ready") }

        let col = Gtk.vbox(spacing: 0)
        Gtk.setAllMargins(col, 12)

        func mentions(_ entry: ReadyEntry) -> String? {
            entry.openMentions.isEmpty ? nil : "Open mentions: \(entry.openMentions.joined(separator: ", "))"
        }

        func projects(of entries: [ReadyEntry]) -> [(project: String, entries: [ReadyEntry])] {
            var parts: [(project: String, entries: [ReadyEntry])] = []
            for e in entries {
                if parts.last?.project == e.item.project {
                    parts[parts.count - 1].entries.append(e)
                } else {
                    parts.append((e.item.project, [e]))
                }
            }
            return parts
        }

        if !list.priority.isEmpty {
            let h = Gtk.label("Priority (\(list.priority.count))", classes: ["bocka-heading"])
            Gtk.setMargins(h, top: 8, bottom: 4)
            Gtk.append(col, h)
            for entry in list.priority {
                Gtk.append(col, SharedWidgets.listCard(item: entry.item, model: model, note: mentions(entry)))
            }
        }

        func addGroup(_ title: String, _ entries: [ReadyEntry]) {
            guard !entries.isEmpty else { return }
            let h = Gtk.label(title, classes: ["bocka-heading"])
            Gtk.setMargins(h, top: 10, bottom: 2)
            Gtk.append(col, h)
            for part in projects(of: entries) {
                let pTitle = model.store.item(part.project)?.title ?? part.project
                let ph = Gtk.label(pTitle, classes: ["bocka-muted"])
                Gtk.setMargins(ph, top: 6, bottom: 2)
                Gtk.append(col, ph)
                for entry in part.entries {
                    Gtk.append(col, SharedWidgets.listCard(item: entry.item, model: model, note: mentions(entry)))
                }
            }
        }

        addGroup("Reviewed (\(list.reviewed.count))", list.reviewed)
        addGroup("\(ReadyList.notReviewedWarning) (\(list.notReviewed.count))", list.notReviewed)

        let bgFiller = Gtk.vbox(spacing: 0)
        gtk_widget_set_vexpand(bgFiller, 1)
        Gtk.onClick(bgFiller, button: 1) { _, _, _, _ in model.showOverview() }
        Gtk.append(col, bgFiller)

        return Gtk.scrolled(col)
    }

    // MARK: In Progress View

    private static func buildInProgressView(model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let claims = model.claims
        if claims.isEmpty { return Gtk.emptyPane("Nothing is in progress") }

        let col = Gtk.vbox(spacing: 0)
        Gtk.setAllMargins(col, 12)

        let names = Set(claims.compactMap(\.claimedBy)).sorted()
        for name in names {
            let own = claims.filter { $0.claimedBy == name }
            let h = Gtk.label("\(name) (\(own.count))", classes: ["bocka-heading"])
            Gtk.setMargins(h, top: 8, bottom: 4)
            Gtk.append(col, h)
            for item in own {
                let readiness = model.store.readiness(of: item)
                let blocked = readiness.state == .inProgress ? nil : "Not workable: \(readiness.reason)"
                let card = SharedWidgets.listCard(
                    item: item,
                    model: model,
                    note: "Since \(item.claimed ?? "an unknown date")",
                    second: blocked,
                    inPlace: true,
                    live: model.liveStatus(item)
                )
                Gtk.append(col, card)
            }
        }

        let bgFiller = Gtk.vbox(spacing: 0)
        gtk_widget_set_vexpand(bgFiller, 1)
        Gtk.onClick(bgFiller, button: 1) { _, _, _, _ in model.showOverview() }
        Gtk.append(col, bgFiller)

        return Gtk.scrolled(col)
    }

    // MARK: Needs You View

    private static func buildNeedsYouView(model: LinuxModel, parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget> {
        let groups = model.decisions
        if groups.isEmpty { return Gtk.emptyPane("Nothing needs you") }

        let col = Gtk.vbox(spacing: 0)
        Gtk.setAllMargins(col, 12)

        for group in groups {
            let hdr = Gtk.hbox(spacing: 6)
            Gtk.setMargins(hdr, top: 12, bottom: 4, start: 8, end: 8)
            if group.id != DecisionQueue.discussID {
                Gtk.append(hdr, Gtk.label(group.id, classes: ["bocka-mono-muted"]))
            }
            let title = Gtk.label(group.title, classes: ["bocka-heading"], ellipsize: true)
            Gtk.append(hdr, title)
            Gtk.append(hdr, Gtk.label("\(group.entries.count)", classes: ["bocka-muted"]))
            Gtk.append(hdr, Gtk.spacer())
            if group.unblocks > 0 {
                Gtk.append(hdr, Gtk.label("unblocks \(group.unblocks)", classes: ["bocka-caption"]))
            }
            Gtk.append(col, hdr)

            for entry in group.entries {
                Gtk.append(col, buildDecisionRow(entry: entry, model: model, parentWindow: parentWindow))
            }
        }

        let bgFiller = Gtk.vbox(spacing: 0)
        gtk_widget_set_vexpand(bgFiller, 1)
        Gtk.onClick(bgFiller, button: 1) { _, _, _, _ in model.showOverview() }
        Gtk.append(col, bgFiller)

        return Gtk.scrolled(col)
    }

    private static func buildDecisionRow(entry: DecisionEntry, model: LinuxModel,
                                         parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget> {
        let request = entry.request
        let also = request.alsoWaiting.map { "Also \($0.reason)" }
        let waiting = entry.unblocks > 0 ? "Unblocks \(entry.unblocks)" : nil
        let parts = [waiting, also].compactMap { $0 }
        let second = parts.isEmpty ? nil : parts.joined(separator: ". ")

        let box = Gtk.vbox(spacing: 0)
        let card = SharedWidgets.listCard(
            item: request.item,
            model: model,
            note: request.text,
            second: second,
            tag: request.kind == .marker ? "marked" : request.kind.rawValue
        )
        Gtk.append(box, card)

        if request.kind == .decision || request.kind == .action {
            let answersWidget: UnsafeMutablePointer<GtkWidget>?
            if request.kind == .decision {
                answersWidget = SharedWidgets.answerButtons(item: request.item, model: model)
            } else {
                answersWidget = SharedWidgets.actionButtons(item: request.item, model: model)
            }
            let pictures = (model.store.item(request.item.id) ?? request.item).pictures

            if let answersWidget {
                let wrap = bocka_wrap_box_new(16, 8)!
                Gtk.setMargins(wrap, top: 2, bottom: 8, start: 30, end: 8)
                gtk_widget_set_size_request(answersWidget, 280, -1)
                bocka_wrap_box_append(wrap, answersWidget)

                if let newest = pictures.last {
                    let picCol = Gtk.vbox(spacing: 2)
                    gtk_widget_set_valign(picCol, GTK_ALIGN_START)
                    Gtk.append(picCol, SharedWidgets.pictureWidget(line: newest, model: model, size: .thumbnail, parentWindow: parentWindow))
                    if pictures.count > 1 {
                        Gtk.append(picCol, Gtk.label("+\(pictures.count - 1) more in the item", classes: ["bocka-caption"]))
                    }
                    bocka_wrap_box_append(wrap, picCol)
                }
                Gtk.append(box, wrap)
            }
        }
        return box
    }

    // MARK: Outline View

    private static func buildOutlineView(model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let rows = model.rows
        if rows.isEmpty {
            return Gtk.emptyPane(model.isSearching ? "No matches" : "No items")
        }

        let col = Gtk.vbox(spacing: 0)
        Gtk.setAllMargins(col, 12)

        var scrollWidget: UnsafeMutablePointer<GtkWidget>?
        var targetWidget: UnsafeMutablePointer<GtkWidget>?

        for row in rows {
            let w = buildOutlineRow(row: row, model: model)
            if row.id == model.scrollTarget { targetWidget = w }
            Gtk.append(col, w)
        }

        let bgFiller = Gtk.vbox(spacing: 0)
        gtk_widget_set_vexpand(bgFiller, 1)
        Gtk.onClick(bgFiller, button: 1) { _, _, _, _ in model.showOverview() }
        Gtk.append(col, bgFiller)

        let sc = Gtk.scrolled(col)
        scrollWidget = sc

        if let target = targetWidget, let sc = scrollWidget {
            model.scrollTarget = nil
            g_object_ref(sc)
            g_object_ref(target)
            Gtk.idle {
                bocka_scroll_to_widget(sc, target)
                g_object_unref(target)
                g_object_unref(sc)
            }
        }
        return sc
    }

    private static func buildOutlineRow(row: OutlineRow, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let item = row.item
        let selected = model.selectedItem == item.id

        let hbox = Gtk.hbox(spacing: 6)
        bocka_widget_add_class(hbox, "bocka-flat-row")
        if selected { bocka_widget_add_class(hbox, "selected") }
        if !item.status.isOpen { bocka_widget_add_class(hbox, "closed-row") }
        if row.depth > 0 { Gtk.setMargins(hbox, start: Int32(row.depth) * 20) }

        // Expand/collapse chevron
        if row.hasChildren {
            let isExp = model.expanded.contains(item.id)
            let chev = bocka_sidebar_icon_new(isExp ? "chevron-down" : "chevron-right", 12)!
            gtk_widget_set_halign(chev, GTK_ALIGN_CENTER)
            gtk_widget_set_valign(chev, GTK_ALIGN_CENTER)
            let id = item.id
            let btn = Gtk.childButton(chev, style: "bocka-icon-btn", tooltip: isExp ? "Collapse" : "Expand") {
                model.toggle(id)
            }
            gtk_widget_set_size_request(btn, 20, 20)
            gtk_widget_set_valign(btn, GTK_ALIGN_CENTER)
            Gtk.append(hbox, btn)
        } else {
            let blank = Gtk.hbox(spacing: 0)
            gtk_widget_set_size_request(blank, 20, 20)
            Gtk.append(hbox, blank)
        }

        // Status glyph/control
        let statusCtrl = SharedWidgets.statusControl(item: item, model: model)
        gtk_widget_set_valign(statusCtrl, GTK_ALIGN_CENTER)
        Gtk.append(hbox, statusCtrl)

        // Display ID
        let idLbl = Gtk.label(item.displayID(inLane: !model.isSearching), classes: ["bocka-mono-muted"])
        gtk_widget_set_valign(idLbl, GTK_ALIGN_CENTER)
        Gtk.append(hbox, idLbl)

        // Title
        let titleClasses = item.kind == .segment ? ["bocka-bold"] : []
        let titleLbl = Gtk.label(item.title, classes: titleClasses, ellipsize: true)
        gtk_widget_set_valign(titleLbl, GTK_ALIGN_CENTER)
        Gtk.append(hbox, titleLbl)

        // Below counter
        if let counter = model.counterText(item.id) {
            let cl = Gtk.label(counter, classes: ["bocka-muted"])
            gtk_widget_set_valign(cl, GTK_ALIGN_CENTER)
            if let tip = model.counterHelp(item.id) { gtk_widget_set_tooltip_text(cl, tip) }
            Gtk.append(hbox, cl)
        }

        Gtk.append(hbox, Gtk.spacer())
        Gtk.append(hbox, SharedWidgets.badges(item: item, model: model))

        let id = item.id
        let hasChildren = row.hasChildren
        Gtk.onClick(hbox, button: 1) { nPress, _, _, _ in
            if nPress == 2 && hasChildren {
                model.toggle(id)
            } else {
                model.openInPlace(id)
            }
        }

        Gtk.onContextMenu(hbox) { pop in
            Gtk.popoverMenu(pop) { box in
                Gtk.menuItem(box, pop, title: "Copy ID") { model.copyID(id) }
                if model.isEditable {
                    Gtk.menuItem(box, pop, title: "Move to...") { model.onOpenPrompt?(.moveTo(id: id)) }
                    Gtk.menuItem(box, pop, title: "New child") { model.onOpenPrompt?(.newItem(parent: id)) }
                }
                SharedWidgets.appendPriorityMenu(box, pop, item: item, model: model)
                SharedWidgets.appendHoldMenu(box, pop, item: item, model: model)
            }
        }

        // Drag and Drop when editable & not searching
        if model.isEditable && !model.isSearching {
            Gtk.enableDragSource(hbox, text: id, onBegin: {
                model.dragging = id
            }, onEnd: {
                if model.dragging == id { model.dragging = nil }
            })
            Gtk.enableDropTarget(hbox, onMotion: { _, y, _, height in
                guard let dragged = model.dragging else { return 0 }
                let zone = DropZone.at(y: y, height: Double(max(height, 1)))
                guard DropPlan.plan(model.store, dragged: dragged, target: id, zone: zone) != nil else { return 0 }
                switch zone {
                case .before: return 1
                case .into: return 2
                case .after: return 3
                }
            }, onDrop: { payload, _, y, _, height in
                let zone = DropZone.at(y: y, height: Double(max(height, 1)))
                model.drop(payload, on: id, zone: zone, payload: payload)
            })
        }

        return hbox
    }

    // MARK: Note View & Editor

    private static func buildNoteView(note: Note, model: LinuxModel,
                                      parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 10)
        Gtk.setAllMargins(col, 16)

        if let draft = model.noteDraft, draft.name == note.name {
            let titleEntry = Gtk.entry(placeholder: "Title", text: draft.title, classes: ["bocka-title"])
            Gtk.onEntryChanged(titleEntry) { text in
                model.noteDraft?.title = text
            }
            if model.editorToGiveTheKeys == "note:" + note.name {
                model.editorToGiveTheKeys = nil
                bocka_focus_when_shown(titleEntry)
            }
            Gtk.append(col, titleEntry)

            let tv = gtk_text_view_new()!
            let tvPtr = UnsafeMutableRawPointer(tv).assumingMemoryBound(to: GtkTextView.self)
            gtk_text_view_set_wrap_mode(tvPtr, GTK_WRAP_WORD_CHAR)
            bocka_widget_add_class(tv, "bocka-editor-view")
            bocka_textview_set_text(tv, draft.body)
            Gtk.onTextViewChanged(tv) {
                model.noteDraft?.body = Gtk.getTextViewText(tv)
            }
            let tvScroll = Gtk.scrolled(tv)
            gtk_widget_set_size_request(tvScroll, -1, 320)
            bocka_widget_add_class(tvScroll, "bocka-editor-frame")
            Gtk.append(col, tvScroll)

            let buttons = Gtk.hbox(spacing: 8)
            Gtk.append(buttons, Gtk.spacer())
            Gtk.append(buttons, Gtk.button("Cancel", style: "bocka-quiet") {
                model.cancelNoteEditor()
            })
            Gtk.append(buttons, Gtk.button("Save", style: "bocka-primary") {
                if let d = model.noteDraft {
                    model.saveNote(note.name, title: d.title, body: d.body, base: d.base)
                }
            })
            Gtk.append(col, buttons)
        } else {
            let hdr = Gtk.hbox(spacing: 8)
            let titleLbl = Gtk.label(note.title, classes: ["bocka-title"], wrap: true, selectable: true)
            gtk_widget_set_hexpand(titleLbl, 1)
            Gtk.append(hdr, titleLbl)
            if model.isEditable {
                Gtk.append(hdr, Gtk.button("Retire", style: "bocka-quiet",
                                           tooltip: "Take this note out of every view into notes/retired/ (Undo brings it back)") {
                    model.retireNote(note.name)
                })
                Gtk.append(hdr, Gtk.button("Edit", style: "bocka-quiet") {
                    model.openNoteEditor(note)
                })
            }
            Gtk.append(col, hdr)

            if let lines = note.sourceLines {
                Gtk.append(col, Gtk.label("Source lines \(lines.description)", classes: ["bocka-muted"]))
            }
            Gtk.append(col, SharedWidgets.bodyBlocks(BodyDisplay.blocks(in: BodyDisplay.withoutLead(note.body, imported: note.sourceLines != nil)), model: model, parentWindow: parentWindow))
        }

        return Gtk.scrolled(col)
    }
}
