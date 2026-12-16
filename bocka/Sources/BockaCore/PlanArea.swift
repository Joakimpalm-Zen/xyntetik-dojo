import Foundation
// A rectangle's own questions (what it holds, where its middle is) come with Foundation on Linux and
// with CoreGraphics on macOS.
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Which of a window's events are meant for the plan's own part of it.
///
/// A window of Bocka's own is all plan. Inside another app the plan is one part of a window that
/// also holds that app's own things, and a key or a click meant for those is not the plan's to take:
/// not for its plain-letter keys, and not to drop while a change is on its way to the plan's host.
/// The window code measures; these say what the measures mean, so they can be tested without a window.
public enum PlanArea {
    /// A click belongs to the plan when it lands inside the plan's part.
    public static func holds(click point: CGPoint, area: CGRect) -> Bool {
        area.contains(point)
    }

    /// While the plan's view is in no window. In Bocka's own app that is the moment before its window
    /// is up, and everything in the window is the plan's, as it was when a window of Bocka's own was
    /// the only place a plan could be. In another app it is whenever the app shows something else in
    /// the plan's place (another tab), and then nothing is the plan's: not a letter typed into the
    /// app's own pane, and not a click or a key to drop while a change is on its way to the plan's host.
    public static func holdsEverythingWhileNotShown(hosted: Bool) -> Bool {
        !hosted
    }

    /// A key belongs to the plan when what has the focus stands inside the plan's part, judged by its
    /// middle: a field at the edge is inside or outside, never both. `focus` is nil when nothing that is
    /// shown has the focus, and the keys are then the plan's for as long as the plan is what is shown.
    public static func holds(focus: CGRect?, area: CGRect) -> Bool {
        guard let focus else { return true }
        return area.contains(CGPoint(x: focus.midX, y: focus.midY))
    }
}
