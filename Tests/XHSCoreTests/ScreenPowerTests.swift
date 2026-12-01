import Testing
@testable import XHSCore

/// D77: the window paints only while the screen is on and its shield is down.
@Suite struct ScreenPowerTests {
    @Test func paintsOnlyWhileTheScreenIsOnAndUnshielded() {
        #expect(ScreenPower().paints)
        #expect(ScreenPower(powerSaveMode: 0, shielded: false).paints)
        // -1 is mutter's "unsupported": nothing says the screen is off, so the window paints.
        #expect(ScreenPower(powerSaveMode: -1, shielded: false).paints)
        for off: Int32 in [1, 2, 3] {
            #expect(!ScreenPower(powerSaveMode: off, shielded: false).paints)
        }
        #expect(!ScreenPower(powerSaveMode: 0, shielded: true).paints)
        #expect(!ScreenPower(powerSaveMode: 3, shielded: true).paints)
    }

    @Test func aChangeIsReportedOnlyWhenWhetherItPaintsChanges() {
        var screen = ScreenPower()
        #expect(screen.update(powerSaveMode: 0, shielded: false) == nil)
        #expect(screen.update(powerSaveMode: 0, shielded: true) == false)
        #expect(screen.update(powerSaveMode: 0, shielded: true) == nil)
        // Still shielded: the screen going off changes nothing the window does.
        #expect(screen.update(powerSaveMode: 3, shielded: true) == nil)
        #expect(screen.update(powerSaveMode: 3, shielded: false) == nil)
        #expect(screen.update(powerSaveMode: 0, shielded: false) == true)
        #expect(screen.update(powerSaveMode: 1, shielded: false) == false)
        #expect(screen.update(powerSaveMode: -1, shielded: false) == true)
        #expect(screen == ScreenPower(powerSaveMode: -1, shielded: false))
    }
}
