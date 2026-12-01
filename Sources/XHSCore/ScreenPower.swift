/// D77: whether the window paints, from the screen's state.
///
/// A frame the window commits while the screen is off is never shown, and the compositor (mutter) keeps
/// each such frame's presentation feedback until the screen is on again, then sends them all at once,
/// 20 bytes a frame. Past 1 MiB of events queued for one client it cuts that client off, and every pane
/// with it. So the window paints only while the screen is on and its shield is down. The panes' programs,
/// their terminals' text and the bus go on either way; only the painting waits.
public struct ScreenPower: Equatable, Sendable {
    /// mutter's PowerSaveMode: -1 unsupported, 0 on, 1 standby, 2 suspend, 3 off.
    public var powerSaveMode: Int32
    /// The screen shield is up (org.gnome.ScreenSaver's Active).
    public var shielded: Bool

    public init(powerSaveMode: Int32 = 0, shielded: Bool = false) {
        self.powerSaveMode = powerSaveMode
        self.shielded = shielded
    }

    /// The screen is on, or nothing says it is off, and no shield covers it.
    public var paints: Bool { powerSaveMode <= 0 && !shielded }

    /// The screen's state as the session reports it: whether the window paints now, when that changed; nil
    /// when it did not.
    public mutating func update(powerSaveMode mode: Int32, shielded up: Bool) -> Bool? {
        let before = paints
        powerSaveMode = mode
        shielded = up
        return paints == before ? nil : paints
    }
}
