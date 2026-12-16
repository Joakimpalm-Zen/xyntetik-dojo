import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
import Testing
@testable import BockaCore

/// Which events are the plan's when it is one part of a window that holds other things too.
@Suite struct PlanAreaTests {
    /// The plan's part: the right two thirds of a window 900 wide and 600 high, under a strip of tabs.
    private let area = CGRect(x: 300, y: 0, width: 600, height: 560)

    @Test func aClickIsThePlansWhenItLandsInThePlansPart() {
        #expect(PlanArea.holds(click: CGPoint(x: 600, y: 300), area: area))
        #expect(PlanArea.holds(click: CGPoint(x: 300, y: 0), area: area))            // its own corner
        #expect(!PlanArea.holds(click: CGPoint(x: 100, y: 300), area: area))         // the part beside it
        #expect(!PlanArea.holds(click: CGPoint(x: 600, y: 580), area: area))         // the strip above it
        #expect(!PlanArea.holds(click: CGPoint(x: 299.5, y: 300), area: area))
        #expect(!PlanArea.holds(click: CGPoint(x: 600, y: 300), area: .zero))        // a plan that is given no room takes nothing
    }

    @Test func aKeyIsThePlansWhenTheFocusStandsInThePlansPart() {
        #expect(PlanArea.holds(focus: CGRect(x: 400, y: 100, width: 200, height: 24), area: area))
        #expect(!PlanArea.holds(focus: CGRect(x: 20, y: 100, width: 260, height: 400), area: area))    // a pane beside the plan
        #expect(!PlanArea.holds(focus: CGRect(x: 320, y: 565, width: 200, height: 24), area: area))    // a field in the strip above
        // by its middle: what reaches over the edge is on the side most of it is on
        #expect(PlanArea.holds(focus: CGRect(x: 250, y: 100, width: 200, height: 24), area: area))
        #expect(!PlanArea.holds(focus: CGRect(x: 150, y: 100, width: 200, height: 24), area: area))
        // the whole window's own view, with the plan filling most of it: the plan's
        #expect(PlanArea.holds(focus: CGRect(x: 0, y: 0, width: 900, height: 600), area: area))
        // in a window of Bocka's own the plan is all of the content
        let own = CGRect(x: 0, y: 0, width: 900, height: 560)
        #expect(PlanArea.holds(focus: CGRect(x: 10, y: 10, width: 100, height: 20), area: own))
    }

    @Test func withNothingInFocusTheKeysAreThePlans() {
        #expect(PlanArea.holds(focus: nil, area: area))
    }

    /// The plan's view is in no window: in Bocka's own app everything is still the plan's; in another
    /// app, which then shows something of its own in the plan's place, nothing is.
    @Test func whileThePlanIsNotShownNothingOfAnotherAppsIsThePlans() {
        #expect(PlanArea.holdsEverythingWhileNotShown(hosted: false))
        #expect(!PlanArea.holdsEverythingWhileNotShown(hosted: true))
    }
}
