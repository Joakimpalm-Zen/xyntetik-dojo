import AppKit
import BockaCore
import SwiftUI

/// Keys that no menu can hold: a menu's plain letter would also fire while a text field has focus.
enum KeyMonitor {
    private enum Code {
        static let returnKey: UInt16 = 36
        static let keypadEnter: UInt16 = 76
        static let escape: UInt16 = 53
        static let down: UInt16 = 125
        static let up: UInt16 = 126
    }

    static func install(_ model: AppModel) {
        _ = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak model] event in
            guard let model else { return event }
            return handle(event, in: event.window, isKey: event.window?.isKeyWindow == true, model: model) ? nil : event
        }
        // The press is only seen here, never taken: what was clicked still gets its click.
        _ = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak model] event in
            if let model { pressed(at: event.locationInWindow, in: event.window, model: model) }
            return event
        }
    }

    /// A press in the plan's part of its window that lands on no text field takes the keys from
    /// whatever had them: a field of the plan's own (its search field), or something of the app's the
    /// plan is a part of (a terminal). Without it a click on an item chose the item and the next
    /// letter still went to that field. A press on a field is the field's own business.
    /// `point` is in the window's measures. Returns whether the keys were taken.
    @discardableResult
    static func pressed(at point: NSPoint, in window: NSWindow?, model: AppModel) -> Bool {
        guard let window, window === model.planWindow, window.attachedSheet == nil,
              let (planWindow, frame) = PlanEvents.area(model), planWindow === window,
              PlanArea.holds(click: point, area: frame) else { return false }
        if isTextField(hit(point, in: window)) { return false }
        // nothing has them already
        guard window.firstResponder !== window else { return false }
        return window.makeFirstResponder(nil)
    }

    /// What a press at `point` lands on, if it is a view of AppKit's own.
    static func hit(_ point: NSPoint, in window: NSWindow) -> NSView? {
        guard let content = window.contentView else { return nil }
        return content.hitTest(content.superview?.convert(point, from: nil) ?? point)
    }

    /// A text field, a text view, or something inside one (the editor a field being edited stands in).
    static func isTextField(_ view: NSView?) -> Bool {
        var at = view
        while let here = at {
            if here is NSText || here is NSTextField { return true }
            at = here.superview
        }
        return false
    }

    /// True when the key was used. The self-test passes it events it makes itself, posted nowhere, and
    /// says itself whether the window is key, since an off-screen window never is.
    static func handle(_ event: NSEvent, in window: NSWindow?, isKey: Bool, model: AppModel) -> Bool {
        // A letter in an open panel or an alert is not meant for the plan.
        guard let window, window === model.planWindow, isKey, window.attachedSheet == nil else { return false }
        // Nor is a letter typed into another part of the window, when the plan shares it.
        guard PlanEvents.focusIsPlans(in: window, model) else { return false }
        if model.paletteOpen { return palette(event, model) }
        if model.isHosted, let key = hostedKey(event, in: window) {
            act(key, model)
            return true
        }
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              !(window.firstResponder is NSText),
              let key = event.charactersIgnoringModifiers else { return false }
        // Escape closes the open item and shows the overview, in every view. A field being edited
        // keeps its Escape (the guard above), and with nothing open the key passes on.
        if event.keyCode == Code.escape { return model.escapeKey() }
        return model.statusKey(key)
    }

    /// In another app's window the plan's command keys come here, since the menu bar is the app's.
    /// Which keys those are is the core's to say, and tested there.
    private static func hostedKey(_ event: NSEvent, in window: NSWindow) -> PlanKey? {
        let flags = event.modifierFlags
        return PlanKeys.hosted(characters: event.charactersIgnoringModifiers ?? "",
                               up: event.keyCode == Code.up, down: event.keyCode == Code.down,
                               command: flags.contains(.command), shift: flags.contains(.shift),
                               option: flags.contains(.option), control: flags.contains(.control),
                               editingText: window.firstResponder is NSText)
    }

    private static func act(_ key: PlanKey, _ model: AppModel) {
        switch key {
        case .undo: model.undo()
        case .redo: model.redo()
        case .search: model.focusSearch()
        case .palette: model.openPalette()
        case .moveUp: if model.isEditable { model.moveSelected(by: -1) }
        case .moveDown: if model.isEditable { model.moveSelected(by: 1) }
        case .moveTo: if model.isEditable, let id = model.selectedItem { model.prompt = .moveTo(id: id) }
        }
    }

    /// The field keeps the letters; the menu takes the keys that move and choose.
    private static func palette(_ event: NSEvent, _ model: AppModel) -> Bool {
        switch event.keyCode {
        case Code.down: model.movePalette(by: 1)
        case Code.up: model.movePalette(by: -1)
        case Code.returnKey, Code.keypadEnter: model.runPalette()
        case Code.escape: model.closePalette()
        default: return false
        }
        return true
    }
}

/// Whether an event of the app is meant for the plan's part of its window. The measuring is here;
/// what the measures mean is `PlanArea`'s, in the core.
enum PlanEvents {
    /// A click or a key, the events that do something. What scrolls, draws and times is not asked about.
    static func isInput(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
             .keyDown, .keyUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            return true
        default:
            return false
        }
    }

    /// The plan's part of its window, in the window's own measures, or nil while it is not shown.
    static func area(_ model: AppModel?) -> (window: NSWindow, frame: NSRect)? {
        guard let view = model?.planArea, let window = view.window, !view.isHiddenOrHasHiddenAncestor else { return nil }
        return (window, view.convert(view.bounds, to: nil))
    }

    /// With no model everything in the plan's window is the plan's. While the plan's view is in no
    /// window it depends on whose app it is: see `PlanArea.holdsEverythingWhileNotShown`.
    static func arePlans(_ event: NSEvent, _ model: AppModel?) -> Bool {
        guard let model else { return true }
        guard model.planArea != nil else { return PlanArea.holdsEverythingWhileNotShown(hosted: model.isHosted) }
        guard let (window, frame) = area(model), event.window === window else { return false }
        if event.type == .keyDown || event.type == .keyUp { return focusIsPlans(in: window, model) }
        return PlanArea.holds(click: event.locationInWindow, area: frame)
    }

    static func focusIsPlans(in window: NSWindow, _ model: AppModel) -> Bool {
        guard model.planArea != nil else { return PlanArea.holdsEverythingWhileNotShown(hosted: model.isHosted) }
        guard let (planWindow, frame) = area(model), planWindow === window else { return false }
        // What has the focus: a view, or for a field being edited the field its editor stands in for.
        var focus = window.firstResponder as? NSView
        if let editor = focus as? NSText, let field = editor.delegate as? NSView { focus = field }
        guard let focus, focus.window === window, !focus.isHiddenOrHasHiddenAncestor else {
            return PlanArea.holds(focus: nil, area: frame)
        }
        return PlanArea.holds(focus: focus.convert(focus.bounds, to: nil), area: frame)
    }
}

/// Tells the model which window is the plan's.
struct PlanWindowReader: NSViewRepresentable {
    let model: AppModel

    final class Reader: NSView {
        var model: AppModel?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // This view is the background of the plan's content: where it is, the plan is.
            if let window {
                model?.planWindow = window
                model?.planArea = self
            } else if model?.planArea === self {
                // A reader that leaves takes back only its own word. When one page gives way to another
                // (the page that says a plan is being fetched, to the plan) the new page's reader can be
                // in the window before the old one has left; the old one then cleared the word the new
                // one had just set, and a plan with no place in the window takes no key in another app.
                model?.planArea = nil
            }
        }
    }

    func makeNSView(context: Context) -> Reader {
        let view = Reader()
        view.model = model
        return view
    }

    func updateNSView(_ view: Reader, context: Context) {}
}
