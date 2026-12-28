import AppKit
import BockaUI
import SwiftUI

@main
struct XHSApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared

    init() {
        Headless.begin()
    }

    var body: some Scene {
        Window("Xyntetik Dojo", id: "main") {
            ContentView().environmentObject(model)
        }
        .commands {
            // Text size for every pane, as in any terminal app.
            CommandGroup(after: .toolbar) {
                Button("Bigger Text") { model.zoom(1) }.keyboardShortcut("+", modifiers: .command)
                Button("Smaller Text") { model.zoom(-1) }.keyboardShortcut("-", modifiers: .command)
                Button("Default Text Size") { model.zoom(nil) }.keyboardShortcut("0", modifiers: .command)
            }
            // D80: the same key in every harness; the bus writes the one each harness has for it.
            CommandGroup(after: .pasteboard) {
                Button("Find in Pane…") { model.findInPane() }
                    .keyboardShortcut("f", modifiers: .command)
                    .disabled(model.picking || model.focusedPane == nil)
                Button("Send Now") { model.sendNow() }.keyboardShortcut(.return, modifiers: .command)
            }
            // The tabs: All on Cmd-1, the first eight panes on Cmd-2 to Cmd-9, and the step keys Terminal.app uses.
            CommandMenu("Tabs") {
                // The plan's tab is first in the strip and has a key of its own: Command-1 stays All.
                if model.plan != nil {
                    Button("Bocka") { model.show(.bocka) }.keyboardShortcut("b", modifiers: .command)
                }
                Button("All") { model.show(tab: nil) }.keyboardShortcut("1", modifiers: .command)
                ForEach(Array(model.agents.prefix(8).enumerated()), id: \.element.id) { i, item in
                    Button(item.name) { model.show(tab: item.id) }
                        .keyboardShortcut(KeyEquivalent(Character(String(i + 2))), modifiers: .command)
                }
                Divider()
                Button("Next Tab") { model.stepTab(1) }.keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Previous Tab") { model.stepTab(-1) }.keyboardShortcut("[", modifiers: [.command, .shift])
            }
            // The plan's commands as one menu with no keys: Command-N, Command-1, 2, 3 and the standard
            // New, Undo and Paste stay Dojo's. The plan's own keys work while the focus is in the plan.
            if let plan = model.plan {
                BockaHost.PlanMenu(model: plan)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    // NSWindow holds its delegate weakly.
    private var mainWindowCloseDelegate: MainWindowCloseDelegate?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            if !Headless.isRequested { NSApp.setActivationPolicy(.regular) }
            AppModel.shared.applyAppearance()
            for window in NSApp.windows {
                window.backgroundColor = Theme.bg
                window.titlebarAppearsTransparent = true
                // The centred toolbar item contains both the mark and name. Keep the native controls.
                window.titleVisibility = .hidden
            }
            if let window = NSApp.windows.first(where: { $0.canBecomeMain }) {
                let closeDelegate = MainWindowCloseDelegate(original: window.delegate) {
                    NSApp.terminate(nil)
                }
                mainWindowCloseDelegate = closeDelegate
                window.delegate = closeDelegate
                AppModel.shared.watchFocus(of: window)
            }
            let model = AppModel.shared
            // The plan's keys: they act only while the focus stands in the plan's part of the window.
            if let plan = model.plan { BockaHost.installKeys(plan) }
            if model.smoke {
                model.runSmoke()
            } else {
                model.startNotifying()
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.markSeen() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Cmd-W or Cmd-Q with sessions running ends every one of them, so it asks first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            // First whether the window may go at all: with an edit in the plan that is not saved the
            // plan is shown and asks, and on a no nothing is ending, so the sessions are not asked about.
            if let plan = AppModel.shared.plan, BockaHost.unsavedEdits(plan) != nil {
                AppModel.shared.show(.bocka)
                if !BockaHost.mayLeave(plan) { return .terminateCancel }
            }
            let live = AppModel.shared.livePanes
            guard live > 0, !AppModel.shared.smoke else { return .terminateNow }
            let alert = NSAlert()
            alert.messageText = "Quit Xyntetik Dojo?"
            alert.informativeText = live == 1 ? "One session is still running; quitting ends it." : "\(live) sessions are still running; quitting ends them all."
            alert.addButton(withTitle: "Quit")
            alert.addButton(withTitle: "Cancel")
            return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            // The plan's last look is remembered and what was changed in the last seconds still goes out.
            if let plan = AppModel.shared.plan { BockaHost.leave(plan) }
            AppModel.shared.closeAll()
        }
    }
}
