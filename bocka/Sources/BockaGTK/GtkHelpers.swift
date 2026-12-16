import CBockaGTK
import Foundation

// MARK: - Closure boxes for C callbacks

private final class VoidBox {
    let fn: () -> Void
    init(_ fn: @escaping () -> Void) { self.fn = fn }
}

private final class IntBox {
    let fn: (Int32) -> Void
    init(_ fn: @escaping (Int32) -> Void) { self.fn = fn }
}

private final class StrBox {
    let fn: (String) -> Void
    init(_ fn: @escaping (String) -> Void) { self.fn = fn }
}

private final class BoolReturnBox {
    let fn: () -> Bool
    init(_ fn: @escaping () -> Bool) { self.fn = fn }
}

private final class KeyBox {
    let fn: (UInt32, UInt32, UInt32) -> Bool
    init(_ fn: @escaping (UInt32, UInt32, UInt32) -> Bool) { self.fn = fn }
}

private final class ClickBox {
    let fn: (Int32, Double, Double, Int32) -> Void
    init(_ fn: @escaping (Int32, Double, Double, Int32) -> Void) { self.fn = fn }
}

private final class PopoverBox {
    let fn: (UnsafeMutablePointer<GtkWidget>) -> Void
    init(_ fn: @escaping (UnsafeMutablePointer<GtkWidget>) -> Void) { self.fn = fn }
}

private final class DragBox {
    let onBegin: () -> Void
    let onEnd: () -> Void
    init(onBegin: @escaping () -> Void, onEnd: @escaping () -> Void) {
        self.onBegin = onBegin
        self.onEnd = onEnd
    }
}

private final class DropBox {
    let onMotion: (Double, Double, Int32, Int32) -> Int32
    let onLeave: () -> Void
    let onDrop: (String, Double, Double, Int32, Int32) -> Void
    init(onMotion: @escaping (Double, Double, Int32, Int32) -> Int32,
         onLeave: @escaping () -> Void,
         onDrop: @escaping (String, Double, Double, Int32, Int32) -> Void) {
        self.onMotion = onMotion
        self.onLeave = onLeave
        self.onDrop = onDrop
    }
}

private func releaseBox<T: AnyObject>(_ ptr: UnsafeMutableRawPointer?, as type: T.Type) {
    guard let ptr else { return }
    Unmanaged<T>.fromOpaque(ptr).release()
}

// MARK: - Signal connectors

enum Gtk {
    static func onActivate(_ app: UnsafeMutablePointer<GtkApplication>, _ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_app_on_activate(app, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func onShutdown(_ app: UnsafeMutablePointer<GtkApplication>, _ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_app_on_shutdown(app, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func onWindowClose(_ window: UnsafeMutablePointer<GtkWindow>, _ fn: @escaping () -> Bool) {
        let ptr = Unmanaged.passRetained(BoolReturnBox(fn)).toOpaque()
        bocka_window_on_close(window, ptr, { p in
            guard let p else { return 0 }
            return Unmanaged<BoolReturnBox>.fromOpaque(p).takeUnretainedValue().fn() ? 1 : 0
        }, { releaseBox($0, as: BoolReturnBox.self) })
    }

    static func onClicked(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_on_clicked(widget, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func onToggled(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (Bool) -> Void) {
        let ptr = Unmanaged.passRetained(IntBox { fn($0 != 0) }).toOpaque()
        bocka_on_toggled(widget, ptr, { p, v in
            guard let p else { return }
            Unmanaged<IntBox>.fromOpaque(p).takeUnretainedValue().fn(v)
        }, { releaseBox($0, as: IntBox.self) })
    }

    static func onEntryChanged(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (String) -> Void) {
        let ptr = Unmanaged.passRetained(StrBox(fn)).toOpaque()
        bocka_on_entry_changed(widget, ptr, { p, s in
            guard let p else { return }
            Unmanaged<StrBox>.fromOpaque(p).takeUnretainedValue().fn(s.map(String.init(cString:)) ?? "")
        }, { releaseBox($0, as: StrBox.self) })
    }

    static func onEntryActivate(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping (String) -> Void) {
        let ptr = Unmanaged.passRetained(StrBox(fn)).toOpaque()
        bocka_on_entry_activate(widget, ptr, { p, s in
            guard let p else { return }
            Unmanaged<StrBox>.fromOpaque(p).takeUnretainedValue().fn(s.map(String.init(cString:)) ?? "")
        }, { releaseBox($0, as: StrBox.self) })
    }

    static func onTextViewChanged(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_on_textview_changed(widget, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func onKeyPressed(_ widget: UnsafeMutablePointer<GtkWidget>, capture: Bool = false, _ fn: @escaping (UInt32, UInt32, UInt32) -> Bool) {
        let ptr = Unmanaged.passRetained(KeyBox(fn)).toOpaque()
        bocka_on_key_pressed(widget, capture ? 1 : 0, ptr, { p, kv, kc, st in
            guard let p else { return 0 }
            return Unmanaged<KeyBox>.fromOpaque(p).takeUnretainedValue().fn(kv, kc, st) ? 1 : 0
        }, { releaseBox($0, as: KeyBox.self) })
    }

    static func onClick(_ widget: UnsafeMutablePointer<GtkWidget>, button: Int32 = 1,
                        _ fn: @escaping (Int32, Double, Double, Int32) -> Void) {
        let ptr = Unmanaged.passRetained(ClickBox(fn)).toOpaque()
        bocka_on_click(widget, button, ptr, { p, n, x, y, btn in
            guard let p else { return }
            Unmanaged<ClickBox>.fromOpaque(p).takeUnretainedValue().fn(n, x, y, btn)
        }, { releaseBox($0, as: ClickBox.self) })
    }

    /// A press anywhere inside `widget`, told first and then left to what was pressed: unlike `onClick`
    /// it takes the click from nobody.
    static func onPressSeen(_ widget: UnsafeMutablePointer<GtkWidget>, _ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_on_press_seen(widget, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func onContextMenu(_ widget: UnsafeMutablePointer<GtkWidget>, _ builder: @escaping (UnsafeMutablePointer<GtkWidget>) -> Void) {
        let ptr = Unmanaged.passRetained(PopoverBox(builder)).toOpaque()
        bocka_on_context_menu(widget, ptr, { p, pop in
            guard let p, let pop else { return }
            Unmanaged<PopoverBox>.fromOpaque(p).takeUnretainedValue().fn(pop)
        }, { releaseBox($0, as: PopoverBox.self) })
    }

    static func onPopoverButton(_ button: UnsafeMutablePointer<GtkWidget>, _ builder: @escaping (UnsafeMutablePointer<GtkWidget>) -> Void) {
        let ptr = Unmanaged.passRetained(PopoverBox(builder)).toOpaque()
        bocka_on_popover_button(button, ptr, { p, pop in
            guard let p, let pop else { return }
            Unmanaged<PopoverBox>.fromOpaque(p).takeUnretainedValue().fn(pop)
        }, { releaseBox($0, as: PopoverBox.self) })
    }

    static func enableDragSource(_ widget: UnsafeMutablePointer<GtkWidget>, text: String,
                                 onBegin: @escaping () -> Void = {}, onEnd: @escaping () -> Void = {}) {
        let ptr = Unmanaged.passRetained(DragBox(onBegin: onBegin, onEnd: onEnd)).toOpaque()
        bocka_enable_drag_source(widget, text, ptr, { p in
            guard let p else { return }
            Unmanaged<DragBox>.fromOpaque(p).takeUnretainedValue().onBegin()
        }, { p in
            guard let p else { return }
            Unmanaged<DragBox>.fromOpaque(p).takeUnretainedValue().onEnd()
        }, { releaseBox($0, as: DragBox.self) })
    }

    static func enableDropTarget(_ widget: UnsafeMutablePointer<GtkWidget>,
                                 onMotion: @escaping (Double, Double, Int32, Int32) -> Int32,
                                 onLeave: @escaping () -> Void = {},
                                 onDrop: @escaping (String, Double, Double, Int32, Int32) -> Void) {
        let ptr = Unmanaged.passRetained(DropBox(onMotion: onMotion, onLeave: onLeave, onDrop: onDrop)).toOpaque()
        bocka_enable_drop_target(widget, ptr, { p, x, y, w, h in
            guard let p else { return 0 }
            return Unmanaged<DropBox>.fromOpaque(p).takeUnretainedValue().onMotion(x, y, w, h)
        }, { p in
            guard let p else { return }
            Unmanaged<DropBox>.fromOpaque(p).takeUnretainedValue().onLeave()
        }, { p, s, x, y, w, h in
            guard let p, let s else { return }
            Unmanaged<DropBox>.fromOpaque(p).takeUnretainedValue().onDrop(String(cString: s), x, y, w, h)
        }, { releaseBox($0, as: DropBox.self) })
    }

    @discardableResult
    static func timeout(ms: UInt32, _ fn: @escaping () -> Bool) -> UInt32 {
        let ptr = Unmanaged.passRetained(BoolReturnBox(fn)).toOpaque()
        return bocka_timeout_add(ms, ptr, { p in
            guard let p else { return 0 }
            return Unmanaged<BoolReturnBox>.fromOpaque(p).takeUnretainedValue().fn() ? 1 : 0
        }, { releaseBox($0, as: BoolReturnBox.self) })
    }

    /// Runs what the main loop has waiting, without waiting for more: drawing, timers that are due,
    /// answers handed over from other threads. For a call that has to wait and may not freeze the window.
    static func runPending() {
        while g_main_context_pending(nil) != 0 { g_main_context_iteration(nil, 0) }
    }

    /// The same, for at most `turns` turns of the loop: for a caller that has something of its own to
    /// look at in between, and must not be kept from it by a loop that always has something waiting.
    static func runPending(turns: Int) {
        var left = turns
        while left > 0, g_main_context_pending(nil) != 0 {
            g_main_context_iteration(nil, 0)
            left -= 1
        }
    }

    static func idle(_ fn: @escaping () -> Void) {
        let ptr = Unmanaged.passRetained(VoidBox(fn)).toOpaque()
        bocka_idle_add(ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    static func pickFolder(parent: UnsafeMutablePointer<GtkWindow>?, title: String, initial: String? = nil, _ fn: @escaping (String) -> Void) {
        let ptr = Unmanaged.passRetained(StrBox(fn)).toOpaque()
        bocka_pick_folder(parent, title, initial, ptr, { p, s in
            guard let p, let s else { return }
            Unmanaged<StrBox>.fromOpaque(p).takeUnretainedValue().fn(String(cString: s))
        }, { releaseBox($0, as: StrBox.self) })
    }

    static func pickFile(parent: UnsafeMutablePointer<GtkWindow>?, title: String, _ fn: @escaping (String) -> Void) {
        let ptr = Unmanaged.passRetained(StrBox(fn)).toOpaque()
        bocka_pick_file(parent, title, ptr, { p, s in
            guard let p, let s else { return }
            Unmanaged<StrBox>.fromOpaque(p).takeUnretainedValue().fn(String(cString: s))
        }, { releaseBox($0, as: StrBox.self) })
    }

    static func alertUnsaved(parent: UnsafeMutablePointer<GtkWindow>?, heading: String, body: String, _ fn: @escaping (Int32) -> Void) {
        let ptr = Unmanaged.passRetained(IntBox(fn)).toOpaque()
        bocka_alert_unsaved(parent, heading, body, ptr, { p, choice in
            guard let p else { return }
            Unmanaged<IntBox>.fromOpaque(p).takeUnretainedValue().fn(choice)
        }, { releaseBox($0, as: IntBox.self) })
    }

    static func watch(path: String, onChange: @escaping () -> Void) -> OpaquePointer? {
        let ptr = Unmanaged.passRetained(VoidBox(onChange)).toOpaque()
        return bocka_watcher_new(path, ptr, { p in
            guard let p else { return }
            Unmanaged<VoidBox>.fromOpaque(p).takeUnretainedValue().fn()
        }, { releaseBox($0, as: VoidBox.self) })
    }

    // MARK: - Widget constructors

    static func hbox(spacing: Int32 = 6) -> UnsafeMutablePointer<GtkWidget> {
        gtk_box_new(GTK_ORIENTATION_HORIZONTAL, spacing)!
    }

    static func vbox(spacing: Int32 = 6) -> UnsafeMutablePointer<GtkWidget> {
        gtk_box_new(GTK_ORIENTATION_VERTICAL, spacing)!
    }

    static func append(_ box: UnsafeMutablePointer<GtkWidget>, _ child: UnsafeMutablePointer<GtkWidget>) {
        gtk_box_append(UnsafeMutableRawPointer(box).assumingMemoryBound(to: GtkBox.self), child)
    }

    static func spacer() -> UnsafeMutablePointer<GtkWidget> {
        let w = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 0)!
        gtk_widget_set_hexpand(w, 1)
        return w
    }

    static func label(_ text: String, classes: [String] = [], wrap: Bool = false, selectable: Bool = false,
                      ellipsize: Bool = false, lines: Int32 = 0, xalign: Float = 0) -> UnsafeMutablePointer<GtkWidget> {
        let l = gtk_label_new(text)!
        let lbl = OpaquePointer(l)
        gtk_label_set_xalign(lbl, xalign)
        if wrap {
            gtk_label_set_wrap(lbl, 1)
            gtk_label_set_wrap_mode(lbl, PANGO_WRAP_WORD_CHAR)
        }
        if selectable { gtk_label_set_selectable(lbl, 1) }
        if ellipsize { gtk_label_set_ellipsize(lbl, PANGO_ELLIPSIZE_END) }
        if lines > 0 { gtk_label_set_lines(lbl, lines) }
        for c in classes { bocka_widget_add_class(l, c) }
        return l
    }

    static func markupLabel(_ markup: String, fallback: String? = nil, classes: [String] = [], wrap: Bool = true,
                            selectable: Bool = false) -> UnsafeMutablePointer<GtkWidget> {
        let l = gtk_label_new(nil)!
        let lbl = OpaquePointer(l)
        bocka_label_set_markup_safe(l, markup, fallback ?? markup)
        gtk_label_set_xalign(lbl, 0)
        if wrap {
            gtk_label_set_wrap(lbl, 1)
            gtk_label_set_wrap_mode(lbl, PANGO_WRAP_WORD_CHAR)
        }
        if selectable { gtk_label_set_selectable(lbl, 1) }
        for c in classes { bocka_widget_add_class(l, c) }
        return l
    }

    static func button(_ title: String, style: String = "bocka-quiet", tooltip: String? = nil,
                       enabled: Bool = true, action: (() -> Void)? = nil) -> UnsafeMutablePointer<GtkWidget> {
        let b = gtk_button_new_with_label(title)!
        bocka_widget_add_class(b, style)
        if let tooltip, !tooltip.isEmpty { gtk_widget_set_tooltip_text(b, tooltip) }
        gtk_widget_set_sensitive(b, enabled ? 1 : 0)
        if let action { onClicked(b, action) }
        return b
    }

    static func childButton(_ child: UnsafeMutablePointer<GtkWidget>, style: String = "bocka-plain",
                            tooltip: String? = nil, enabled: Bool = true,
                            action: (() -> Void)? = nil) -> UnsafeMutablePointer<GtkWidget> {
        let b = gtk_button_new()!
        gtk_button_set_child(UnsafeMutableRawPointer(b).assumingMemoryBound(to: GtkButton.self), child)
        bocka_widget_add_class(b, style)
        if let tooltip, !tooltip.isEmpty { gtk_widget_set_tooltip_text(b, tooltip) }
        gtk_widget_set_sensitive(b, enabled ? 1 : 0)
        if let action { onClicked(b, action) }
        return b
    }

    static func entry(placeholder: String, text: String = "", classes: [String] = []) -> UnsafeMutablePointer<GtkWidget> {
        let e = gtk_entry_new()!
        let ent = UnsafeMutableRawPointer(e).assumingMemoryBound(to: GtkEntry.self)
        gtk_entry_set_placeholder_text(ent, placeholder)
        if !text.isEmpty {
            gtk_editable_set_text(OpaquePointer(e), text)
        }
        for c in classes { bocka_widget_add_class(e, c) }
        return e
    }

    static func setText(_ editable: UnsafeMutablePointer<GtkWidget>, _ text: String) {
        gtk_editable_set_text(OpaquePointer(editable), text)
    }

    static func getText(_ editable: UnsafeMutablePointer<GtkWidget>) -> String {
        gtk_editable_get_text(OpaquePointer(editable)).map(String.init(cString:)) ?? ""
    }

    static func getTextViewText(_ tv: UnsafeMutablePointer<GtkWidget>) -> String {
        guard let c = bocka_textview_get_text(tv) else { return "" }
        defer { g_free(c) }
        return String(cString: c)
    }

    static func scrolled(_ child: UnsafeMutablePointer<GtkWidget>, hPolicy: GtkPolicyType = GTK_POLICY_NEVER,
                         vPolicy: GtkPolicyType = GTK_POLICY_AUTOMATIC) -> UnsafeMutablePointer<GtkWidget> {
        let sc = gtk_scrolled_window_new()!
        let sw = OpaquePointer(sc)
        gtk_scrolled_window_set_policy(sw, hPolicy, vPolicy)
        gtk_scrolled_window_set_child(sw, child)
        gtk_widget_set_vexpand(sc, 1)
        gtk_widget_set_hexpand(sc, 1)
        return sc
    }

    static func tag(_ text: String, tone: String, tooltip: String? = nil) -> UnsafeMutablePointer<GtkWidget> {
        let l = label(text, classes: ["bocka-tag", "tag-\(tone)"])
        gtk_widget_set_valign(l, GTK_ALIGN_CENTER)
        if let tooltip, !tooltip.isEmpty { gtk_widget_set_tooltip_text(l, tooltip) }
        return l
    }

    static func emptyPane(_ text: String) -> UnsafeMutablePointer<GtkWidget> {
        let box = vbox(spacing: 10)
        gtk_widget_set_halign(box, GTK_ALIGN_CENTER)
        gtk_widget_set_valign(box, GTK_ALIGN_CENTER)
        gtk_widget_set_hexpand(box, 1)
        gtk_widget_set_vexpand(box, 1)
        let mark = bocka_mark_new(40, 0.6)!
        gtk_widget_set_halign(mark, GTK_ALIGN_CENTER)
        append(box, mark)
        let lbl = label(text, classes: ["bocka-muted"], xalign: 0.5)
        gtk_widget_set_halign(lbl, GTK_ALIGN_CENTER)
        append(box, lbl)
        return box
    }

    static func popoverMenu(_ popover: UnsafeMutablePointer<GtkWidget>, build: (UnsafeMutablePointer<GtkWidget>) -> Void) {
        let box = vbox(spacing: 2)
        bocka_widget_add_class(box, "bocka-menu-box")
        build(box)
        if gtk_widget_get_first_child(box) != nil {
            gtk_popover_set_child(UnsafeMutableRawPointer(popover).assumingMemoryBound(to: GtkPopover.self), box)
        }
    }

    static func menuItem(_ box: UnsafeMutablePointer<GtkWidget>, _ popover: UnsafeMutablePointer<GtkWidget>,
                         title: String, enabled: Bool = true, action: @escaping () -> Void) {
        let b = gtk_button_new()!
        let lbl = label(title, classes: ["bocka-menu-label"])
        gtk_button_set_child(UnsafeMutableRawPointer(b).assumingMemoryBound(to: GtkButton.self), lbl)
        bocka_widget_add_class(b, "bocka-menu-item")
        gtk_widget_set_sensitive(b, enabled ? 1 : 0)
        let pop = popover
        onClicked(b) {
            gtk_popover_popdown(UnsafeMutableRawPointer(pop).assumingMemoryBound(to: GtkPopover.self))
            idle(action)
        }
        append(box, b)
    }

    static func menuSeparator(_ box: UnsafeMutablePointer<GtkWidget>) {
        let sep = gtk_separator_new(GTK_ORIENTATION_HORIZONTAL)!
        bocka_widget_add_class(sep, "bocka-menu-sep")
        append(box, sep)
    }

    static func setMargins(_ w: UnsafeMutablePointer<GtkWidget>, top: Int32 = 0, bottom: Int32 = 0, start: Int32 = 0, end: Int32 = 0) {
        if top != 0 { gtk_widget_set_margin_top(w, top) }
        if bottom != 0 { gtk_widget_set_margin_bottom(w, bottom) }
        if start != 0 { gtk_widget_set_margin_start(w, start) }
        if end != 0 { gtk_widget_set_margin_end(w, end) }
    }

    static func setAllMargins(_ w: UnsafeMutablePointer<GtkWidget>, _ m: Int32) {
        setMargins(w, top: m, bottom: m, start: m, end: m)
    }
}

// MARK: - Inline Markdown to Pango Markup

enum InlineMarkdown {
    static func escape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    /// Converts inline Markdown (**bold**, *italic*, `code`, [label](url)) to valid Pango markup.
    static func toPango(_ input: String) -> String {
        let chars = Array(input)
        let n = chars.count
        var i = 0
        var out = ""
        out.reserveCapacity(n + 32)

        func appendEscaped(_ ch: Character) {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }

        while i < n {
            // Inline code: `...`
            if chars[i] == "`" {
                var j = i + 1
                while j < n && chars[j] != "`" { j += 1 }
                if j < n && j > i + 1 {
                    let inner = String(chars[(i + 1)..<j])
                    out += "<tt>" + escape(inner) + "</tt>"
                    i = j + 1
                    continue
                }
            }
            // Bold: **...**
            if i + 1 < n && chars[i] == "*" && chars[i + 1] == "*" {
                var j = i + 2
                while j + 1 < n && !(chars[j] == "*" && chars[j + 1] == "*") { j += 1 }
                if j + 1 < n && j > i + 2 {
                    let inner = String(chars[(i + 2)..<j])
                    out += "<b>" + toPango(inner) + "</b>"
                    i = j + 2
                    continue
                }
            }
            // Italic: *...* (only on word boundaries so arithmetic/identifiers like a*b + c*d stay untouched)
            let prevBoundary = (i == 0) || chars[i - 1].isWhitespace || "([\"'\u{2014}\u{2013}-:;,.".contains(chars[i - 1])
            if chars[i] == "*" && prevBoundary && (i + 1 < n && !chars[i + 1].isWhitespace && chars[i + 1] != "*") {
                var j = i + 1
                while j < n && chars[j] != "*" { j += 1 }
                let nextBoundary = (j + 1 >= n) || chars[j + 1].isWhitespace || ")]\"'.,;:!?\u{2014}\u{2013}-".contains(chars[j + 1])
                if j < n && j > i + 1 && !chars[j - 1].isWhitespace && nextBoundary {
                    let inner = String(chars[(i + 1)..<j])
                    out += "<i>" + toPango(inner) + "</i>"
                    i = j + 1
                    continue
                }
            }
            // Markdown link: [text](url)
            if chars[i] == "[" {
                var j = i + 1
                while j < n && chars[j] != "]" { j += 1 }
                if j + 1 < n && chars[j] == "]" && chars[j + 1] == "(" {
                    var k = j + 2
                    while k < n && chars[k] != ")" { k += 1 }
                    if k < n {
                        let label = String(chars[(i + 1)..<j])
                        let url = String(chars[(j + 2)..<k])
                        let escUrl = escape(url).replacingOccurrences(of: "\"", with: "&quot;")
                        if url.hasPrefix("http://") || url.hasPrefix("https://") {
                            out += "<a href=\"\(escUrl)\"><span foreground=\"#0B5E54\">\(toPango(label))</span></a>"
                        } else {
                            out += toPango(label)
                        }
                        i = k + 1
                        continue
                    }
                }
            }
            appendEscaped(chars[i])
            i += 1
        }
        return out
    }
}

// MARK: - GDK Key constants

enum GdkKey {
    static let escape: UInt32 = 0xff1b
    static let returnKey: UInt32 = 0xff0d
    static let kpEnter: UInt32 = 0xff8d
    static let up: UInt32 = 0xff52
    static let down: UInt32 = 0xff54
    static let left: UInt32 = 0xff51
    static let right: UInt32 = 0xff53
    static let f5: UInt32 = 0xffc2
    static let key1: UInt32 = 0x031
    static let key2: UInt32 = 0x032
    static let key3: UInt32 = 0x033

    static let shiftMask: UInt32 = GDK_SHIFT_MASK.rawValue
    static let controlMask: UInt32 = GDK_CONTROL_MASK.rawValue
    static let altMask: UInt32 = GDK_ALT_MASK.rawValue
    static let superMask: UInt32 = GDK_SUPER_MASK.rawValue
}
