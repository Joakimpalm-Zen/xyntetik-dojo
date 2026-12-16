import BockaCore
import CBockaGTK
import Foundation

// MARK: - Shared UI Builders (StatusControl, Badges, Menus, AnswerButtons, ActionButtons, Pictures, BodyBlocks)

enum SharedWidgets {
    // MARK: Status Control

    static func statusControl(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let glyph = bocka_status_glyph_new(item.status.rawValue, 16)!
        gtk_widget_set_tooltip_text(glyph, item.status.rawValue)
        guard model.isEditable else { return glyph }

        let btn = Gtk.childButton(glyph, style: "bocka-plain", tooltip: item.status.rawValue)
        if model.opensMenu(item) {
            Gtk.onPopoverButton(btn) { pop in
                buildStatusMenu(pop, item: item, model: model)
            }
        } else {
            Gtk.onClicked(btn) {
                model.toggleStatus(item)
            }
            Gtk.onContextMenu(btn) { pop in
                buildStatusMenu(pop, item: item, model: model)
            }
        }
        return btn
    }

    static func buildStatusMenu(_ popover: UnsafeMutablePointer<GtkWidget>, item: Item, model: LinuxModel) {
        Gtk.popoverMenu(popover) { box in
            for status in ItemStatus.allCases {
                let title = status.requiresNote ? "\(status.rawValue)..." : status.rawValue
                Gtk.menuItem(box, popover, title: title, enabled: status != item.status) {
                    model.choose(status, for: item)
                }
            }
        }
    }

    // MARK: Priority & Hold Context Menu items

    static func appendPriorityMenu(_ box: UnsafeMutablePointer<GtkWidget>, _ popover: UnsafeMutablePointer<GtkWidget>,
                                   item: Item, model: LinuxModel) {
        guard model.isEditable, item.kind != .project, item.status.isOpen else { return }
        Gtk.menuSeparator(box)
        if let spot = model.queuePlace(item.id) {
            Gtk.menuItem(box, popover, title: "Move Up in Priority", enabled: spot.place > 1) {
                model.moveInQueue(item.id, up: true)
            }
            Gtk.menuItem(box, popover, title: "Move Down in Priority", enabled: spot.place < spot.of) {
                model.moveInQueue(item.id, up: false)
            }
            Gtk.menuItem(box, popover, title: "Remove from Priority") {
                model.setQueued(item.id, false)
            }
        } else {
            Gtk.menuItem(box, popover, title: "Add to Priority") {
                model.setQueued(item.id, true)
            }
        }
    }

    static func appendHoldMenu(_ box: UnsafeMutablePointer<GtkWidget>, _ popover: UnsafeMutablePointer<GtkWidget>,
                               item: Item, model: LinuxModel) {
        guard model.isEditable, item.kind != .project else { return }
        Gtk.menuSeparator(box)
        Gtk.menuItem(box, popover, title: "Put on hold...") {
            model.onOpenPrompt?(.hold(id: item.id))
        }
        if item.hold != nil {
            Gtk.menuItem(box, popover, title: "Release hold") {
                model.perform { try $0.setHold(item.id, nil) }
            }
        }
        if item.claimedBy != nil {
            Gtk.menuItem(box, popover, title: "Release") {
                model.release(item.id)
            }
        } else if model.store.readiness(of: item).isReady {
            Gtk.menuItem(box, popover, title: "Claim") {
                model.claim(item.id)
            }
        }
    }

    // MARK: Badges

    static func badges(item: Item, model: LinuxModel, inLane: Bool = true) -> UnsafeMutablePointer<GtkWidget> {
        let box = Gtk.hbox(spacing: 4)
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)

        if !model.store.conflicts(of: item.id).isEmpty {
            Gtk.append(box, Gtk.tag("conflict", tone: "blocked", tooltip: "Two items claim this plan ID"))
        }

        let cause = model.store.waitingCause(of: item)
        if let cause, let badge = cause.badge(on: item.id, name: { id in
            model.store.item(id)?.displayID(inLane: inLane && !model.isSearching && model.store.item(id)?.project == item.project) ?? id
        }) {
            let tone: String
            switch cause.state {
            case .blocked: tone = "blocked"
            case .held: tone = "held"
            default: tone = "owner"
            }
            Gtk.append(box, Gtk.tag(badge, tone: tone, tooltip: cause.reason))
        }

        if model.hasDraft(item.id) {
            Gtk.append(box, Gtk.tag("unsaved", tone: "held", tooltip: "An open edit, kept until you save or cancel it"))
        }

        if let name = item.claimedBy {
            Gtk.append(box, Gtk.tag(name, tone: "claim", tooltip: "Claimed by \(name) since \(item.claimed ?? "an unknown date")"))
        }

        let shownState = cause?.source == item.id && cause?.fromMarker == true ? cause?.state : nil
        for marker in item.markers {
            let skip: Bool
            switch marker {
            case "hold": skip = shownState == .held
            case "blocked": skip = shownState == .blocked
            case "owner": skip = shownState == .needsOwner
            default: skip = false
            }
            if !skip {
                Gtk.append(box, Gtk.tag(marker, tone: "neutral"))
            }
        }

        if let size = item.size {
            Gtk.append(box, Gtk.tag(size, tone: "neutral"))
        }
        return box
    }

    // MARK: LiveLine (D15c Dojo pane status)

    static func liveLine(_ live: LiveStatus) -> UnsafeMutablePointer<GtkWidget> {
        let row = Gtk.hbox(spacing: 5)
        let hex: String
        switch live.state {
        case "idle": hex = live.flagged ? "#FF7A5C" : "#14A08F"
        case "running": hex = "#2A47BC"
        case "prompt": hex = "#FF7A5C"
        default: hex = "#514D45"
        }
        let hollow: Int32 = (live.state == nil || live.state == "exited") ? 1 : 0
        let dot = bocka_status_dot_new(hex, hollow, 8)!
        gtk_widget_set_valign(dot, GTK_ALIGN_CENTER)
        Gtk.append(row, dot)
        let txt = Gtk.label(live.text, classes: [live.flagged ? "bocka-caption" : "bocka-caption", live.flagged ? "bocka-error" : "bocka-muted"], ellipsize: true)
        Gtk.append(row, txt)
        gtk_widget_set_tooltip_text(row, live.flagged ? "The pane holding this may have stopped: look at it in Dojo" : "Its pane in Dojo, as Dojo sees it now")
        return row
    }

    // MARK: ListCard (Ready, In Progress, Needs You)

    static func listCard(item: Item, model: LinuxModel, note: String? = nil, second: String? = nil,
                         tag: String? = nil, inPlace: Bool = false, live: LiveStatus? = nil) -> UnsafeMutablePointer<GtkWidget> {
        let current = model.store.item(item.id) ?? item
        let combinedNote = [model.queuePlace(current.id).map { "Priority \($0.place)" }, note]
            .compactMap { $0 }.joined(separator: "; ")

        let card = Gtk.vbox(spacing: 3)
        bocka_widget_add_class(card, "bocka-flat-row")
        if inPlace && model.selectedItem == current.id {
            bocka_widget_add_class(card, "selected")
        }

        let top = Gtk.hbox(spacing: 6)
        let glyph = bocka_status_glyph_new(current.status.rawValue, 15)!
        gtk_widget_set_valign(glyph, GTK_ALIGN_CENTER)
        Gtk.append(top, glyph)

        let idLbl = Gtk.label(current.id, classes: ["bocka-mono-muted"])
        gtk_widget_set_valign(idLbl, GTK_ALIGN_CENTER)
        Gtk.append(top, idLbl)

        let titleLbl = Gtk.label(current.title, ellipsize: true)
        gtk_widget_set_hexpand(titleLbl, 1)
        gtk_widget_set_valign(titleLbl, GTK_ALIGN_CENTER)
        Gtk.append(top, titleLbl)

        if let name = current.claimedBy { Gtk.append(top, Gtk.tag(name, tone: "claim")) }
        if let tag { Gtk.append(top, Gtk.tag(tag, tone: "owner")) }
        if let size = current.size { Gtk.append(top, Gtk.tag(size, tone: "neutral")) }
        Gtk.append(card, top)

        if !combinedNote.isEmpty {
            let nl = Gtk.label(combinedNote, classes: ["bocka-caption"], wrap: true, lines: 2)
            Gtk.setMargins(nl, start: 22)
            Gtk.append(card, nl)
        }
        if let second, !second.isEmpty {
            let sl = Gtk.label(second, classes: ["bocka-caption"], ellipsize: true)
            Gtk.setMargins(sl, start: 22)
            Gtk.append(card, sl)
        }
        if let live {
            let ll = liveLine(live)
            Gtk.setMargins(ll, start: 22)
            Gtk.append(card, ll)
        }

        let id = current.id
        Gtk.onClick(card, button: 1) { _, _, _, _ in
            if inPlace { model.openInPlace(id) } else { model.jump(to: id) }
        }
        Gtk.onContextMenu(card) { pop in
            Gtk.popoverMenu(pop) { box in
                if inPlace {
                    Gtk.menuItem(box, pop, title: "Show in List") { model.jump(to: id) }
                }
                Gtk.menuItem(box, pop, title: "Copy ID") { model.copyID(id) }
                appendPriorityMenu(box, pop, item: current, model: model)
                appendHoldMenu(box, pop, item: current, model: model)
            }
        }
        return card
    }

    // MARK: AnswerButtons

    static func answerButtons(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 6)
        gtk_widget_set_halign(col, GTK_ALIGN_FILL)

        if item.lacksOptions {
            let t = Gtk.tag("no options yet", tone: "blocked")
            gtk_widget_set_halign(t, GTK_ALIGN_START)
            Gtk.append(col, t)
        }
        if let said = item.discussion {
            let txt = "You asked to discuss on \(said.date)\(said.comment.map { ": \($0)" } ?? "")"
            Gtk.append(col, Gtk.label(txt, classes: ["bocka-caption-ink"], wrap: true))
        }

        for row in item.picklist {
            let isDiscuss = row.label.lowercased().hasPrefix("discuss")
            let answerLabel = row.label
            let itemId = item.id
            if isDiscuss {
                let btn = Gtk.button(row.label, style: "bocka-link", tooltip: row.why ?? "Answer \(row.label)", enabled: model.isEditable) {
                    model.perform { try $0.answerDecision(itemId, answerLabel) }
                }
                gtk_widget_set_halign(btn, GTK_ALIGN_START)
                Gtk.append(col, btn)
            } else {
                let rowBtn = answerRowButton(row: row, enabled: model.isEditable) {
                    model.perform { try $0.answerDecision(itemId, answerLabel) }
                }
                Gtk.append(col, rowBtn)
            }
        }

        if model.isEditable {
            let actions = Gtk.hbox(spacing: 12)
            let itemId = item.id
            Gtk.append(actions, Gtk.button("Answer...", style: "bocka-quiet") {
                model.onOpenPrompt?(.answer(id: itemId))
            })
            Gtk.append(actions, Gtk.button("Discuss...", style: "bocka-link") {
                model.onOpenPrompt?(.discuss(id: itemId))
            })
            Gtk.append(col, actions)
        }
        return col
    }

    private static func answerRowButton(row: PicklistRow, enabled: Bool, action: @escaping () -> Void) -> UnsafeMutablePointer<GtkWidget> {
        let strong = row.recommended
        let inner = Gtk.vbox(spacing: 2)
        gtk_widget_set_hexpand(inner, 1)

        let topRow = Gtk.hbox(spacing: 8)
        let titleLbl = Gtk.label(row.label, classes: [strong ? "bocka-answer-strong-title" : "bocka-answer-quiet-title"], wrap: true)
        gtk_label_set_wrap_mode(OpaquePointer(titleLbl), PANGO_WRAP_WORD)
        gtk_widget_set_hexpand(titleLbl, 1)
        Gtk.append(topRow, titleLbl)
        if strong {
            let pill = Gtk.label("Recommended", classes: ["bocka-answer-rec-pill"])
            gtk_widget_set_valign(pill, GTK_ALIGN_START)
            Gtk.append(topRow, pill)
        }
        Gtk.append(inner, topRow)

        if let why = row.why, !why.isEmpty {
            let whyLbl = Gtk.label(why, classes: [strong ? "bocka-answer-strong-why" : "bocka-answer-quiet-why"], wrap: true)
            gtk_label_set_wrap_mode(OpaquePointer(whyLbl), PANGO_WRAP_WORD)
            Gtk.append(inner, whyLbl)
        }

        let tip = row.why.map { "Answer \(row.label): \($0)" } ?? "Answer \(row.label)"
        let btn = Gtk.childButton(inner, style: strong ? "bocka-answer-row-strong" : "bocka-answer-row-quiet", tooltip: tip, enabled: enabled, action: action)
        gtk_widget_set_size_request(btn, -1, -1)
        gtk_widget_set_halign(btn, GTK_ALIGN_FILL)
        return btn
    }

    // MARK: ActionButtons

    static func actionButtons(item: Item, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget>? {
        guard model.isEditable, item.ownerAction != nil else { return nil }
        let row = Gtk.hbox(spacing: 12)
        let id = item.id
        Gtk.append(row, Gtk.button("Done", style: "bocka-primary", tooltip: "You did it and it is right: closes \(id)") {
            model.perform { try $0.confirmAction(id) }
        })
        Gtk.append(row, Gtk.button("Problem...", style: "bocka-link", tooltip: "It did not work: say what went wrong, and the item goes back to the agents") {
            model.onOpenPrompt?(.problem(id: id))
        })
        return row
    }

    // MARK: PictureWidget

    enum PictureSize {
        case full, thumbnail
        var maxWidth: Int32 { self == .full ? 480 : 200 }
        var maxHeight: Int32 { self == .full ? 360 : 120 }
        var decodePixels: Int32 { self == .full ? 960 : 200 }
    }

    static func pictureWidget(line: Pictures.Line, model: LinuxModel, size: PictureSize = .full,
                              parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 4)
        gtk_widget_set_halign(col, size == .full ? GTK_ALIGN_FILL : GTK_ALIGN_START)
        if size == .full { gtk_widget_set_hexpand(col, 1) }

        let slot = Gtk.vbox(spacing: 0)
        if size == .full { gtk_widget_set_hexpand(slot, 1) }
        Gtk.append(col, slot)

        guard let url = model.pictureURL(line), FileManager.default.fileExists(atPath: url.path) else {
            let tile = Gtk.label("Missing: \(line.path)", classes: ["bocka-picture-tile"], wrap: true)
            Gtk.append(slot, tile)
            return col
        }

        // Loading placeholder
        let loadingTile = Gtk.label("Loading \(line.file)", classes: ["bocka-picture-tile"])
        Gtk.append(slot, loadingTile)

        let path = url.path
        let caption = line.caption
        let maxW = size.maxWidth
        let maxH = size.maxHeight
        let isFull = (size == .full)
        let decodePx = size.decodePixels

        // Keep slot alive across async decode
        struct SendablePtr<T>: @unchecked Sendable { let value: T }
        g_object_ref(slot)
        let slotBox = SendablePtr(value: slot)
        let winBox = SendablePtr(value: parentWindow)
        DispatchQueue.global(qos: .utility).async {
            var w: Int32 = 0
            var h: Int32 = 0
            let pb = bocka_decode_pixbuf(path, decodePx, &w, &h)
            let decodedW = w, decodedH = h
            let pbBox = SendablePtr(value: pb)
            DispatchQueue.main.async {
                let s = slotBox.value
                let pBuf = pbBox.value
                defer {
                    if let pBuf { bocka_pixbuf_unref(pBuf) }
                    g_object_unref(s)
                }
                guard gtk_widget_get_root(s) != nil else { return }
                bocka_box_clear(s)
                guard let pBuf, let tex = bocka_texture_from_pixbuf(pBuf), let pic = bocka_picture_from_texture(tex) else {
                    Gtk.append(s, Gtk.label("Cannot be read: \(line.path)", classes: ["bocka-picture-tile"], wrap: true))
                    return
                }

                // Compute display size preserving aspect ratio without overflowing narrow panes
                let fw = Double(max(decodedW, 1)), fh = Double(max(decodedH, 1))
                if isFull {
                    let scale = min(1.0, Double(maxW) / fw, Double(maxH) / fh)
                    let dh = max(Int32(fh * scale), 60)
                    gtk_widget_set_hexpand(pic, 1)
                    gtk_widget_set_halign(pic, GTK_ALIGN_FILL)
                    gtk_widget_set_size_request(pic, -1, dh)
                } else {
                    let scale = min(1.0, Double(maxW) / fw, Double(maxH) / fh)
                    let dw = max(Int32(fw * scale), 40)
                    let dh = max(Int32(fh * scale), 30)
                    gtk_widget_set_size_request(pic, dw, dh)
                }
                bocka_widget_add_class(pic, "bocka-picture-frame")
                gtk_widget_set_overflow(pic, GTK_OVERFLOW_HIDDEN)
                let tip = caption.isEmpty ? "Click to see it full size" : "\(caption). Click to see it full size"
                gtk_widget_set_tooltip_text(pic, tip)
                let parentWin = winBox.value
                Gtk.onClick(pic, button: 1) { _, _, _, _ in
                    PictureWindow.show(path: path, caption: caption, transientFor: parentWin)
                }
                Gtk.append(s, pic)
            }
        }

        if size == .full && !line.caption.isEmpty {
            Gtk.append(col, Gtk.label(line.caption, classes: ["bocka-caption"], wrap: true))
        }
        return col
    }

    // MARK: BodyBlocks

    static func bodyBlocks(_ blocks: [BodyBlock], model: LinuxModel,
                           parentWindow: UnsafeMutablePointer<GtkWindow>?) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 8)
        for block in blocks {
            let row = Gtk.hbox(spacing: 6)
            if block.indent > 0 {
                Gtk.setMargins(row, start: Int32(block.indent) * 16)
            }
            if let marker = block.marker {
                let ml = Gtk.label(marker, classes: ["bocka-muted"])
                gtk_widget_set_valign(ml, GTK_ALIGN_START)
                Gtk.append(row, ml)
            }
            switch block.style {
            case .paragraph:
                let lbl = Gtk.markupLabel(InlineMarkdown.toPango(block.text), fallback: block.text, wrap: true, selectable: true)
                gtk_widget_set_hexpand(lbl, 1)
                Gtk.append(row, lbl)
            case .heading:
                let lbl = Gtk.markupLabel(InlineMarkdown.toPango(block.text), fallback: block.text, classes: ["bocka-heading"], wrap: true, selectable: true)
                gtk_widget_set_hexpand(lbl, 1)
                Gtk.append(row, lbl)
            case .table:
                let lbl = Gtk.label(block.text, classes: ["bocka-mono-caption"], wrap: true, selectable: true)
                gtk_widget_set_hexpand(lbl, 1)
                Gtk.append(row, lbl)
            case .picture:
                if let line = block.picture {
                    Gtk.append(row, pictureWidget(line: line, model: model, size: .full, parentWindow: parentWindow))
                } else {
                    Gtk.append(row, Gtk.label(block.text, wrap: true, selectable: true))
                }
            }
            Gtk.append(col, row)
        }
        return col
    }

    // MARK: Chips (ID jump button & ChipRow)

    static func chip(id: String, model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let target = model.store.item(id)
        let tip = target?.title ?? (model.store.retired.contains(id) ? "Retired: named in the archive" : "Not in this store")
        return Gtk.button(id, style: "bocka-quiet", tooltip: tip, enabled: target != nil) {
            model.jump(to: id)
        }
    }

    static func chipRow(label: String, ids: [String], model: LinuxModel) -> UnsafeMutablePointer<GtkWidget> {
        let col = Gtk.vbox(spacing: 4)
        Gtk.append(col, Gtk.label(label, classes: ["bocka-muted"]))
        if ids.isEmpty {
            Gtk.append(col, Gtk.label("None", classes: ["bocka-muted"]))
        } else {
            let wrap = bocka_wrap_box_new(4, 4)!
            for id in ids {
                bocka_wrap_box_append(wrap, chip(id: id, model: model))
            }
            Gtk.append(col, wrap)
        }
        return col
    }
}
