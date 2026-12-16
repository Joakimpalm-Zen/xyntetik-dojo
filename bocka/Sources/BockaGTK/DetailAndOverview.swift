import BockaCore
import CBockaGTK
import Foundation

// MARK: - Overview Pane (Detail pane when no item is selected)

enum OverviewBuilder {
    static func build(model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let overview = model.overview
        let requests = model.requests
        if overview.changes.isEmpty && requests.isEmpty {
            return Gtk.emptyPane("Nothing new, and nothing waits on you")
        }

        let col = Gtk.vbox(spacing: 18)
        Gtk.setAllMargins(col, 16)

        if !requests.isEmpty {
            let sec = Gtk.vbox(spacing: 2)
            let hdr = Gtk.hbox(spacing: 8)
            Gtk.setMargins(hdr, bottom: 4)
            Gtk.append(hdr, Gtk.label("Waiting on you (\(requests.count))", classes: ["bocka-heading"]))
            Gtk.append(hdr, Gtk.spacer())
            Gtk.append(hdr, Gtk.button("Show all", style: "bocka-quiet") {
                model.selectSidebar(.needsYou)
            })
            Gtk.append(sec, hdr)
            for req in requests.prefix(Overview.shownRequests) {
                Gtk.append(sec, overviewRow(id: req.item.id, title: req.item.title, note: req.kind.rawValue, model: model))
            }
            Gtk.append(col, sec)
        }

        let changesSec = Gtk.vbox(spacing: 2)
        let chHdr = Gtk.hbox(spacing: 8)
        Gtk.setMargins(chHdr, bottom: 4)
        let headingText = model.lastLook.map { "Since you last looked, \(shortTime($0))" } ?? "Latest changes"
        Gtk.append(chHdr, Gtk.label(headingText, classes: ["bocka-heading"]))
        Gtk.append(chHdr, Gtk.spacer())
        if !overview.changes.isEmpty {
            Gtk.append(chHdr, Gtk.button("Mark as seen", style: "bocka-quiet") {
                model.markSeen()
            })
        }
        Gtk.append(changesSec, chHdr)

        if overview.changes.isEmpty {
            Gtk.append(changesSec, Gtk.label("Nothing has changed.", classes: ["bocka-muted"]))
        } else {
            for change in overview.changes {
                let extra = change.count > 1 ? " +\(change.count - 1)" : ""
                let note = "\(change.actor) \(change.operation)\(extra), \(shortTime(change.time))"
                Gtk.append(changesSec, overviewRow(id: change.id, title: change.title, note: note, model: model))
            }
            if overview.more > 0 {
                let more = Gtk.label("\(overview.more) more", classes: ["bocka-caption"])
                Gtk.setMargins(more, top: 4)
                Gtk.append(changesSec, more)
            }
        }
        Gtk.append(col, changesSec)

        return Gtk.scrolled(col)
    }

    private static func shortTime(_ time: String) -> String {
        String(time.dropFirst(5).prefix(11)).replacingOccurrences(of: "T", with: " ")
    }

    private static func overviewRow(id: String, title: String, note: String, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let row = Gtk.hbox(spacing: 6)
        bocka_widget_add_class(row, "bocka-flat-row")
        Gtk.append(row, Gtk.label(id, classes: ["bocka-mono-muted"]))
        let t = Gtk.label(title, ellipsize: true)
        gtk_widget_set_hexpand(t, 1)
        Gtk.append(row, t)
        Gtk.append(row, Gtk.label(note, classes: ["bocka-caption"], ellipsize: true))
        Gtk.onClick(row, button: 1) { _, _, _, _ in model.jump(to: id) }
        return row
    }
}

// MARK: - Detail View

enum DetailBuilder {
    static func build(into host: UnsafeMutablePointer<GtkWidget>, model: LinuxModel,
                      parentWindow: UnsafeMutablePointer<GtkWindow>?) {
        bocka_box_clear(host)

        guard let id = model.selectedItem, let item = model.store.item(id) else {
            Gtk.append(host, OverviewBuilder.build(model: model))
            return
        }

        let form = model.form(for: id)
        let col = Gtk.vbox(spacing: 14)
        Gtk.setAllMargins(col, 16)

        if let draft = form.draft {
            Gtk.append(col, buildEditor(item: item, form: form, draft: draft, model: model))
        } else {
            Gtk.append(col, buildHeader(item: item, model: model))
            for section in DetailSection.allCases {
                if let w = buildSection(section, item: item, model: model, parentWindow: parentWindow) {
                    Gtk.append(col, w)
                }
            }
        }

        Gtk.append(host, Gtk.scrolled(col))
    }

    // MARK: Header

    private static func buildHeader(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let box = Gtk.vbox(spacing: 8)
        Gtk.append(box, Gtk.label(item.title, classes: ["bocka-title"], wrap: true, selectable: true))

        let row = Gtk.hbox(spacing: 8)
        let sc = SharedWidgets.statusControl(item: item, model: model)
        gtk_widget_set_valign(sc, GTK_ALIGN_CENTER)
        Gtk.append(row, sc)

        let idLbl = Gtk.label(item.id, classes: ["bocka-mono"], selectable: true)
        gtk_widget_set_valign(idLbl, GTK_ALIGN_CENTER)
        Gtk.append(row, idLbl)

        Gtk.append(row, SharedWidgets.badges(item: item, model: model, inLane: false))
        Gtk.append(row, Gtk.spacer())

        if model.selectionIsOutsideItsList {
            Gtk.append(row, Gtk.button("Show in List", style: "bocka-quiet", tooltip: "Go to \(item.id) in its project's list") {
                model.showInList()
            })
        }
        if model.isEditable && item.kind != .project {
            let id = item.id
            Gtk.append(row, Gtk.button("Edit", style: "bocka-quiet") {
                model.openItemEditor(id)
            })
        }
        Gtk.append(box, row)
        return box
    }

    // MARK: Editor

    private static func buildEditor(item: Item, form: DraftForm, draft: Draft, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 8)
        let id = item.id

        let titleEntry = Gtk.entry(placeholder: "Title", text: draft.title, classes: ["bocka-title"])
        Gtk.onEntryChanged(titleEntry) { form.draft?.title = $0 }
        Gtk.append(col, titleEntry)
        // Only when the editor was just asked for: the pane is built again on other occasions too, and
        // must not take the keys from the field they are in then.
        if model.editorToGiveTheKeys == id {
            model.editorToGiveTheKeys = nil
            bocka_focus_when_shown(titleEntry)
        }

        let grid = gtk_grid_new()!
        let g = UnsafeMutableRawPointer(grid).assumingMemoryBound(to: GtkGrid.self)
        gtk_grid_set_column_spacing(g, 10)
        gtk_grid_set_row_spacing(g, 6)

        func addRow(_ r: Int32, _ name: String, _ placeholder: String, _ value: String, _ onChange: @escaping (String) -> Void) {
            let lbl = Gtk.label(name, classes: ["bocka-muted"])
            gtk_widget_set_valign(lbl, GTK_ALIGN_CENTER)
            let ent = Gtk.entry(placeholder: placeholder, text: value)
            gtk_widget_set_hexpand(ent, 1)
            Gtk.onEntryChanged(ent, onChange)
            gtk_grid_attach(g, lbl, 0, r, 1, 1)
            gtk_grid_attach(g, ent, 1, r, 1, 1)
        }

        addRow(0, "Size", "S, M, L, XL or M-L", draft.size) { form.draft?.size = $0 }
        addRow(1, "Runs on", "Comma separated", draft.runsOn) { form.draft?.runsOn = $0 }
        addRow(2, "Repos", "Comma separated", draft.repos) { form.draft?.repos = $0 }
        Gtk.append(col, grid)

        let tv = gtk_text_view_new()!
        let tvPtr = UnsafeMutableRawPointer(tv).assumingMemoryBound(to: GtkTextView.self)
        gtk_text_view_set_wrap_mode(tvPtr, GTK_WRAP_WORD_CHAR)
        bocka_widget_add_class(tv, "bocka-editor-view")
        bocka_textview_set_text(tv, draft.body)
        Gtk.onTextViewChanged(tv) {
            form.draft?.body = Gtk.getTextViewText(tv)
        }
        let tvScroll = Gtk.scrolled(tv)
        gtk_widget_set_size_request(tvScroll, -1, 320)
        bocka_widget_add_class(tvScroll, "bocka-editor-frame")
        Gtk.append(col, tvScroll)

        let actions = Gtk.hbox(spacing: 8)
        Gtk.append(actions, Gtk.spacer())
        Gtk.append(actions, Gtk.button("Cancel", style: "bocka-quiet") {
            model.cancelItemEditor(id)
        })
        Gtk.append(actions, Gtk.button("Save", style: "bocka-primary", tooltip: "Save (Ctrl+S)") {
            model.saveItemEditor(id)
        })
        Gtk.append(col, actions)
        return col
    }

    // MARK: Sections

    private static func buildSection(_ section: DetailSection, item: Item, model: LinuxModel,
                                     parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget>? {
        switch section {
        case .text:
            return buildText(item: item, model: model, parentWindow: parentWindow)
        case .strip:
            return buildStrip(item: item, model: model)
        case .waiting:
            return item.kind != .project ? buildWaiting(item: item, model: model) : nil
        case .conflicts:
            let conflicts = model.store.conflicts(of: item.id)
            return conflicts.isEmpty ? nil : SharedWidgets.chipRow(label: "Conflicts with", ids: conflicts, model: model)
        case .dependencies:
            return buildDependencies(item: item, model: model)
        case .mentions:
            return item.mentions.isEmpty ? nil : buildMentions(item: item, model: model)
        case .history:
            return buildHistory(item: item, model: model, parentWindow: parentWindow)
        }
    }

    private static func buildText(item: Item, model: LinuxModel,
                                  parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget>? {
        let col = Gtk.vbox(spacing: 8)
        if let holder = item.definedIn, let host = model.store.item(holder) {
            Gtk.append(col, SharedWidgets.chipRow(label: "Text is in", ids: [holder], model: model))
            Gtk.append(col, SharedWidgets.bodyBlocks(BodyDisplay.blocks(of: host), model: model, parentWindow: parentWindow))
        } else if let holder = item.definedIn, let note = model.store.notes.first(where: { $0.name == holder }) {
            Gtk.append(col, Gtk.label("Text is in the note \(note.title)", classes: ["bocka-muted"], wrap: true))
            Gtk.append(col, SharedWidgets.bodyBlocks(BodyDisplay.blocks(in: note.body), model: model, parentWindow: parentWindow))
        } else {
            let blocks = BodyDisplay.blocks(of: item)
            if blocks.isEmpty { return nil }
            Gtk.append(col, SharedWidgets.bodyBlocks(blocks, model: model, parentWindow: parentWindow))
        }
        return col
    }

    // MARK: Strip

    private static func buildStrip(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let strip = model.store.detailStrip(of: item)
        let col = Gtk.vbox(spacing: 6)

        let wrap = bocka_wrap_box_new(12, 6)!
        for fact in strip.facts {
            let f = Gtk.hbox(spacing: 4)
            Gtk.append(f, Gtk.label(fact.name, classes: ["bocka-caption"]))
            Gtk.append(f, Gtk.label(fact.value, classes: ["bocka-caption-ink"], selectable: true))
            bocka_wrap_box_append(wrap, f)
        }

        // Reviewed toggle
        let id = item.id
        let revCheck = gtk_check_button_new_with_label("Reviewed")!
        gtk_check_button_set_active(UnsafeMutableRawPointer(revCheck).assumingMemoryBound(to: GtkCheckButton.self), item.reviewed ? 1 : 0)
        gtk_widget_set_sensitive(revCheck, (model.isEditable && item.kind != .project) ? 1 : 0)
        Gtk.onToggled(revCheck) { active in
            if active != item.reviewed {
                model.perform { try $0.setReviewed(id, active) }
            }
        }
        bocka_wrap_box_append(wrap, revCheck)

        // Priority toggle + Up / Down
        let spot = model.queuePlace(item.id)
        let prioLabel = spot.map { "Priority \($0.place) of \($0.of)" } ?? "Priority"
        let prioCheck = gtk_check_button_new_with_label(prioLabel)!
        let isQueued = item.priority != nil
        gtk_check_button_set_active(UnsafeMutableRawPointer(prioCheck).assumingMemoryBound(to: GtkCheckButton.self), isQueued ? 1 : 0)
        gtk_widget_set_sensitive(prioCheck, (model.isEditable && item.kind != .project && item.status.isOpen) ? 1 : 0)
        Gtk.onToggled(prioCheck) { active in
            if active != isQueued {
                model.setQueued(id, active)
            }
        }
        bocka_wrap_box_append(wrap, prioCheck)

        if let spot, model.isEditable {
            let moveBox = Gtk.hbox(spacing: 6)
            Gtk.append(moveBox, Gtk.button("Up", style: "bocka-quiet", enabled: spot.place > 1) {
                model.moveInQueue(id, up: true)
            })
            Gtk.append(moveBox, Gtk.button("Down", style: "bocka-quiet", enabled: spot.place < spot.of) {
                model.moveInQueue(id, up: false)
            })
            bocka_wrap_box_append(wrap, moveBox)
        }

        // Add field popover menu
        let hidden = model.store.hiddenFields(of: item, wanted: model.wantedFields)
        if model.isEditable && item.kind != .project && !hidden.isEmpty {
            let addBtn = Gtk.button("Add \u{25BE}", style: "bocka-link", tooltip: "Add a hold, an owner field or a link")
            Gtk.onPopoverButton(addBtn) { pop in
                Gtk.popoverMenu(pop) { box in
                    for field in hidden {
                        Gtk.menuItem(box, pop, title: field.label) {
                            model.wantedFields.insert(field)
                            model.notify(.detail)
                        }
                    }
                }
            }
            bocka_wrap_box_append(wrap, addBtn)
        }

        Gtk.append(col, wrap)

        if item.status.requiresNote || item.statusNote != nil {
            let row = Gtk.hbox(spacing: 6)
            Gtk.append(row, Gtk.label("Status note", classes: ["bocka-caption"]))
            let noteLbl = Gtk.label(item.statusNote ?? "None", classes: ["bocka-caption-ink"], wrap: true, selectable: true)
            gtk_widget_set_hexpand(noteLbl, 1)
            Gtk.append(row, noteLbl)
            if model.isEditable && item.status.requiresNote {
                let st = item.status
                Gtk.append(row, Gtk.button("Edit", style: "bocka-quiet") {
                    model.onOpenPrompt?(.statusNote(id: id, status: st))
                })
            }
            Gtk.append(col, row)
        }

        for line in strip.lines {
            Gtk.append(col, Gtk.label(line, classes: ["bocka-caption-ink"], wrap: true, selectable: true))
        }

        return col
    }

    // MARK: Hold and Owner (WaitingView)

    private static func buildWaiting(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget>? {
        let shown = model.store.shownFields(of: item, wanted: model.wantedFields).filter(\.isWaiting)
        let canClaim = model.isEditable && model.store.readiness(of: item).isReady
        guard !shown.isEmpty || item.claimedBy != nil || canClaim || !item.markers.isEmpty || item.ownerProblem != nil else {
            return nil
        }

        let col = Gtk.vbox(spacing: 8)
        let id = item.id

        if !shown.isEmpty || !item.markers.isEmpty || item.ownerProblem != nil {
            Gtk.append(col, Gtk.label("Hold and owner", classes: ["bocka-heading"]))
        }

        // Claim row
        if let name = item.claimedBy {
            let row = Gtk.hbox(spacing: 8)
            let lbl = Gtk.label("Claimed by \(name) since \(item.claimed ?? "an unknown date")", wrap: true, selectable: true)
            gtk_widget_set_hexpand(lbl, 1)
            Gtk.append(row, lbl)
            if model.isEditable {
                Gtk.append(row, Gtk.button("Release", style: "bocka-quiet") { model.release(id) })
            }
            Gtk.append(col, row)
        } else if canClaim {
            let btn = Gtk.button("Claim", style: "bocka-quiet") { model.claim(id) }
            gtk_widget_set_halign(btn, GTK_ALIGN_START)
            Gtk.append(col, btn)
        }

        // Hold
        if shown.contains(.hold) {
            Gtk.append(col, waitingRow(label: "Hold", value: item.hold, hint: "Reason, then Enter", clear: "Release", model: model) { val in
                model.perform { try $0.setHold(id, val) }
            })
        }

        // Owner decision
        if item.ownerDecision != nil {
            Gtk.append(col, waitingRow(label: "Owner decision", value: item.ownerDecision, hint: "", clear: "Clear", model: model) { val in
                model.perform { try $0.setOwnerDecision(id, val) }
            })
            Gtk.append(col, SharedWidgets.answerButtons(item: item, model: model))
        } else if shown.contains(.ownerDecision), model.isEditable {
            Gtk.append(col, buildDecisionForm(item: item, model: model))
        }

        // Owner action
        if shown.contains(.ownerAction) {
            Gtk.append(col, waitingRow(label: "Owner action", value: item.ownerAction, hint: "What to do, then Enter", clear: "Clear", model: model) { val in
                model.perform { try $0.setOwnerAction(id, val) }
            })
            if let btns = SharedWidgets.actionButtons(item: item, model: model) {
                Gtk.append(col, btns)
            }
        }

        if let said = item.problem {
            let txt = "You reported a problem on \(said.date): \(said.comment). It is back with the agents."
            Gtk.append(col, Gtk.label(txt, classes: ["bocka-caption-ink"], wrap: true, selectable: true))
        }

        if !item.markers.isEmpty {
            let mCol = Gtk.vbox(spacing: 4)
            Gtk.append(mCol, Gtk.label("Marked in the plan", classes: ["bocka-muted"]))
            let wrap = bocka_wrap_box_new(6, 4)!
            for marker in item.markers {
                let chip = Gtk.hbox(spacing: 2)
                Gtk.append(chip, Gtk.tag(marker, tone: "neutral"))
                if model.isEditable {
                    let xBtn = Gtk.button("\u{00D7}", style: "bocka-icon-btn", tooltip: "Clear this marker") {
                        model.clearMarker(marker, on: item)
                    }
                    Gtk.append(chip, xBtn)
                }
                bocka_wrap_box_append(wrap, chip)
            }
            Gtk.append(mCol, wrap)
            Gtk.append(col, mCol)
        }

        return col
    }

    private static func waitingRow(label: String, value: String?, hint: String, clear: String,
                                   model: LinuxModel, onSet: @escaping (String?) -> Void) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 3)
        Gtk.append(col, Gtk.label(label, classes: ["bocka-muted"]))
        if let value {
            let row = Gtk.hbox(spacing: 8)
            let lbl = Gtk.label(value, wrap: true, selectable: true)
            gtk_widget_set_hexpand(lbl, 1)
            Gtk.append(row, lbl)
            if model.isEditable {
                Gtk.append(row, Gtk.button(clear, style: "bocka-quiet") { onSet(nil) })
            }
            Gtk.append(col, row)
        } else if model.isEditable {
            let ent = Gtk.entry(placeholder: hint)
            Gtk.onEntryActivate(ent) { text in
                onSet(text)
            }
            Gtk.append(col, ent)
        }
        return col
    }

    private static func buildDecisionForm(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 5)
        Gtk.append(col, Gtk.label("Owner decision", classes: ["bocka-muted"]))

        let qEntry = Gtk.entry(placeholder: "The question")
        Gtk.append(col, qEntry)

        var labelEntries: [UnsafeMutablePointer<GtkWidget>] = []
        var whyEntries: [UnsafeMutablePointer<GtkWidget>] = []
        for idx in 0..<OwnerOptions.allowed.upperBound {
            let row = Gtk.hbox(spacing: 6)
            let lEnt = Gtk.entry(placeholder: idx == 0 ? "The recommended answer" : "Another answer")
            let wEnt = Gtk.entry(placeholder: "Why, in a few words")
            gtk_widget_set_hexpand(lEnt, 1)
            gtk_widget_set_hexpand(wEnt, 1)
            Gtk.append(row, lEnt)
            Gtk.append(row, wEnt)
            Gtk.append(col, row)
            labelEntries.append(lEnt)
            whyEntries.append(wEnt)
        }

        let foot = Gtk.hbox(spacing: 8)
        Gtk.append(foot, Gtk.label("Two to four answers, the recommended one first.", classes: ["bocka-caption"]))
        Gtk.append(foot, Gtk.spacer())
        let id = item.id
        Gtk.append(foot, Gtk.button("Save question", style: "bocka-primary") {
            let q = Gtk.getText(qEntry)
            let labels = labelEntries.map(Gtk.getText)
            let whys = whyEntries.map(Gtk.getText)
            model.saveDecision(id, question: q, labels: labels, whys: whys)
        })
        Gtk.append(col, foot)
        return col
    }

    // MARK: Dependencies

    private static func buildDependencies(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget>? {
        let shown = model.store.shownFields(of: item, wanted: model.wantedFields)
        let blocks = model.store.blocks(item.id)
        guard !blocks.isEmpty || shown.contains(where: { !$0.isWaiting }) else { return nil }

        let col = Gtk.vbox(spacing: 8)
        Gtk.append(col, Gtk.label("Dependencies", classes: ["bocka-heading"]))
        if shown.contains(.blockedBy) { Gtk.append(col, linkRow(label: "Blocked by", type: .blockedBy, item: item, model: model)) }
        if !blocks.isEmpty { Gtk.append(col, SharedWidgets.chipRow(label: "Blocks", ids: blocks, model: model)) }
        if shown.contains(.sameAs) { Gtk.append(col, linkRow(label: "Same as", type: .sameAs, item: item, model: model)) }
        if shown.contains(.related) { Gtk.append(col, linkRow(label: "Related", type: .related, item: item, model: model)) }
        return col
    }

    private static func linkRow(label: String, type: LinkType, item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 4)
        Gtk.append(col, Gtk.label(label, classes: ["bocka-muted"]))
        let targets = item[keyPath: type.keyPath]
        if targets.isEmpty && !model.isEditable {
            Gtk.append(col, Gtk.label("None", classes: ["bocka-muted"]))
        }
        let wrap = bocka_wrap_box_new(6, 4)!
        let id = item.id
        for target in targets {
            let h = Gtk.hbox(spacing: 2)
            Gtk.append(h, SharedWidgets.chip(id: target, model: model))
            if model.isEditable {
                Gtk.append(h, Gtk.button("\u{00D7}", style: "bocka-icon-btn", tooltip: "Remove") {
                    model.perform { try $0.unlink(id, type, target) }
                })
            }
            bocka_wrap_box_append(wrap, h)
        }
        if model.isEditable && item.kind != .project {
            let addEnt = Gtk.entry(placeholder: "Add ID")
            gtk_widget_set_size_request(addEnt, 96, -1)
            Gtk.onEntryActivate(addEnt) { raw in
                let target = raw.trimmingCharacters(in: .whitespaces)
                if !target.isEmpty {
                    model.perform { try $0.link(id, type, target) }
                }
            }
            bocka_wrap_box_append(wrap, addEnt)
        }
        Gtk.append(col, wrap)
        return col
    }

    // MARK: Mentions

    private static func buildMentions(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 4)
        Gtk.append(col, Gtk.label("Mentions", classes: ["bocka-muted"]))
        let wrap = bocka_wrap_box_new(6, 4)!
        let id = item.id
        for target in item.mentions {
            let canLink = model.store.item(target) != nil || model.store.retired.contains(target)
            if model.isEditable && canLink {
                let chip = Gtk.hbox(spacing: 0)
                bocka_widget_add_class(chip, "bocka-mention-chip")
                let tip = model.store.item(target)?.title ?? "Retired: named in the archive"
                let jumpBtn = Gtk.button(target, style: "bocka-plain", tooltip: tip) {
                    model.jump(to: target)
                }
                Gtk.setMargins(jumpBtn, top: 3, bottom: 3, start: 9, end: 6)
                Gtk.append(chip, jumpBtn)

                let sep = gtk_separator_new(GTK_ORIENTATION_VERTICAL)!
                bocka_widget_add_class(sep, "bocka-mention-sep")
                Gtk.append(chip, sep)

                let chevBtn = Gtk.button("\u{25BE}", style: "bocka-plain", tooltip: "Make \(target) a link of this item")
                Gtk.setMargins(chevBtn, top: 3, bottom: 3, start: 5, end: 6)
                Gtk.onPopoverButton(chevBtn) { pop in
                    Gtk.popoverMenu(pop) { box in
                        Gtk.menuItem(box, pop, title: "Make this: blocked by") { model.perform { try $0.link(id, .blockedBy, target) } }
                        Gtk.menuItem(box, pop, title: "Make this: same as") { model.perform { try $0.link(id, .sameAs, target) } }
                        Gtk.menuItem(box, pop, title: "Make this: related") { model.perform { try $0.link(id, .related, target) } }
                    }
                }
                Gtk.append(chip, chevBtn)
                bocka_wrap_box_append(wrap, chip)
            } else {
                bocka_wrap_box_append(wrap, SharedWidgets.chip(id: target, model: model))
            }
        }
        Gtk.append(col, wrap)
        return col
    }

    // MARK: History

    private static func buildHistory(item: Item, model: LinuxModel,
                                     parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget>? {
        let entries = model.history(of: item.id)
        guard !entries.isEmpty else { return nil }

        let col = Gtk.vbox(spacing: 6)
        Gtk.append(col, Gtk.label("History", classes: ["bocka-heading"]))
        for entry in entries {
            let eBox = Gtk.vbox(spacing: 2)
            Gtk.append(eBox, Gtk.label(ChangeLog.headline(entry), classes: ["bocka-caption"], wrap: true))
            for line in ChangeLog.lines(entry, id: item.id) {
                Gtk.append(eBox, Gtk.label(line, classes: ["bocka-caption-ink"], wrap: true, lines: 2))
            }
            if let pic = Pictures.attached(by: entry, id: item.id) {
                let pw = SharedWidgets.pictureWidget(line: pic, model: model, size: .thumbnail, parentWindow: parentWindow)
                Gtk.setMargins(pw, top: 2)
                Gtk.append(eBox, pw)
            }
            Gtk.append(col, eBox)
        }
        return col
    }
}
