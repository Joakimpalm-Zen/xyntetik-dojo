import AppKit
import ObjectiveC

/// A run with no person at the screen: `--selftest-edit`, `--selftest-walk` or `--shot`. The app has
/// no Dock icon, never activates, and its windows sit off every screen, where they still lay out and
/// draw. Everything is decided before the first window exists, so nothing can flash.
enum Headless {
    /// The plan is shown in another app's window. That app's command line is its own: no word on it
    /// asks Bocka for a run with no person, a self-test or a picture.
    static var hosted = false

    static var isRequested: Bool {
        !hosted && !Set(ProcessInfo.processInfo.arguments).isDisjoint(with: ["--selftest-edit", "--selftest-walk", "--shot"])
    }

    private static let origin = NSPoint(x: -30000, y: -30000)

    static func begin() {
        guard isRequested else { return }
        // In memory only. A saved frame off every screen would open the owner's window there.
        UserDefaults.standard.register(defaults: ["ApplePersistenceIgnoreState": true, "NSQuitAlwaysKeepsWindows": false])
        exchange(NSWindow.self, "makeKeyAndOrderFront:", "bocka_makeKeyAndOrderFront:")
        exchange(NSWindow.self, "orderFront:", "bocka_orderFront:")
        exchange(NSWindow.self, "orderFrontRegardless", "bocka_orderFrontRegardless")
        exchange(NSWindow.self, "constrainFrameRect:toScreen:", "bocka_constrainFrameRect:toScreen:")
        exchange(NSApplication.self, "activateIgnoringOtherApps:", "bocka_activateIgnoringOtherApps:")
        exchange(NSApplication.self, "activate", "bocka_activate")
        NSApplication.shared.setActivationPolicy(.accessory)
    }

    static func exchange(_ type: AnyClass, _ original: String, _ replacement: String) {
        guard let first = class_getInstanceMethod(type, NSSelectorFromString(original)),
              let second = class_getInstanceMethod(type, NSSelectorFromString(replacement)) else { return }
        method_exchangeImplementations(first, second)
    }

    /// Off every screen, and with no saved frame, so this run leaves nothing behind for the next one.
    static func park(_ window: NSWindow) {
        window.setFrameAutosaveName("")
        window.isRestorable = false
        window.ignoresMouseEvents = true
        // Should anything ever pull the window back, there is still nothing to see.
        window.alphaValue = 0
        if !window.isSheet, window.frame.origin != origin { window.setFrameOrigin(origin) }
    }

    /// The visible windows that touch a screen. Empty is what a headless run must keep it.
    static var windowsOnScreen: [NSWindow] {
        NSApp.windows.filter { window in
            window.isVisible && NSScreen.screens.contains { $0.frame.intersects(window.frame) }
        }
    }
}

extension NSWindow {
    @objc func bocka_makeKeyAndOrderFront(_ sender: Any?) {
        Headless.park(self)
        bocka_makeKeyAndOrderFront(sender)
    }

    @objc func bocka_orderFront(_ sender: Any?) {
        Headless.park(self)
        bocka_orderFront(sender)
    }

    @objc func bocka_orderFrontRegardless() {
        Headless.park(self)
        bocka_orderFrontRegardless()
    }

    /// AppKit would pull a window back onto a screen here.
    @objc func bocka_constrainFrameRect(_ rect: NSRect, toScreen screen: NSScreen?) -> NSRect { rect }
}

extension NSApplication {
    @objc func bocka_activateIgnoringOtherApps(_ flag: Bool) {}
    @objc func bocka_activate() {}
}
