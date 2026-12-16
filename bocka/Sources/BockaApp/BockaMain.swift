import BockaUI
import SwiftUI

/// Bocka's own app: one window that is all plan. Everything the window is made of is in BockaUI,
/// so that another app can show the same plan in a part of its own window.
@main
struct BockaMain: App {
    @NSApplicationDelegateAdaptor(BockaDelegate.self) private var delegate
    @StateObject private var model = AppModel()

    init() {
        BockaShell.begin()
    }

    var body: some Scene {
        WindowGroup("Xyntetik Bocka") {
            BockaPlanView(model: model)
                .frame(minWidth: 960, minHeight: 560)
        }
        // SwiftUI resets the title bar when the toolbar arrives, so the scene asks for it as well.
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 800)
        .commands { BockaCommands(model: model) }
    }
}
