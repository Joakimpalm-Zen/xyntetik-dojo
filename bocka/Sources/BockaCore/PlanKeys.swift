import Foundation

/// What a key asks of the plan when the plan is a part of another app's window.
public enum PlanKey: Equatable, Sendable {
    case undo, redo, search, palette, moveUp, moveDown, moveTo
}

/// The plan's command keys in another app's window.
///
/// In Bocka's own app these keys belong to its menu bar. In another app the menu bar is that app's,
/// and so are Command-1, 2, 3 and Command-N, which Bocka's own menus use: an app has its own tabs and
/// its own "new". So there the plan's menu carries no keys at all, and the keys that are left are
/// taken only while the focus stands in the plan's part of the window, where the window's key
/// monitor asks this. What is not listed here is the app's to use.
public enum PlanKeys {
    /// - Parameters:
    ///   - characters: the key without its modifiers, as the system gives it (a letter in either case).
    ///   - up, down: the arrow keys.
    ///   - editingText: a text field has the keys. Undo, redo and the arrows with Option are the field's then.
    public static func hosted(characters: String, up: Bool = false, down: Bool = false, command: Bool, shift: Bool = false,
                              option: Bool = false, control: Bool = false, editingText: Bool = false) -> PlanKey? {
        if control { return nil }
        if up || down {
            guard option, !command, !shift, !editingText else { return nil }
            return up ? .moveUp : .moveDown
        }
        guard command, !option else { return nil }
        switch (characters.lowercased(), shift) {
        case ("z", false): return editingText ? nil : .undo
        case ("z", true): return editingText ? nil : .redo
        case ("f", false): return .search
        case ("k", false): return .palette
        case ("m", true): return .moveTo
        default: return nil
        }
    }
}
