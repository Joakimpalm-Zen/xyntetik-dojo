import AppKit
import Testing
@testable import XHSApp

@Suite @MainActor struct TerminalColourTests {
    @Test func aPaneKeepsTextReadable() {
        _ = NSApplication.shared
        #expect(TerminalPane(name: "t").minimumContrastRatio == 4.5)
    }

    @Test func switchingBothWaysKeepsTheTerminalContentsAndFocusTone() {
        _ = NSApplication.shared
        let pane = TerminalPane(name: "terminal")
        pane.show(Array("still here".utf8))
        pane.dimmed = true
        for dark in [true, false] {
            pane.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            pane.viewDidChangeEffectiveAppearance()
            let palette = Theme.TerminalPalette(dark: dark)
            #expect(pane.nativeBackgroundColor == palette.ground(dimmed: true))
            #expect(pane.nativeForegroundColor == palette.ink)
            #expect(pane.visibleText().contains("still here"))
        }
    }
}
