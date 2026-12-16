import Testing
@testable import BockaCore

/// Which keys the plan takes as a part of another app's window, and which it leaves to the app.
@Suite struct PlanKeysTests {
    @Test func thePlansOwnCommandsAreTaken() {
        #expect(PlanKeys.hosted(characters: "z", command: true) == .undo)
        #expect(PlanKeys.hosted(characters: "Z", command: true, shift: true) == .redo)
        #expect(PlanKeys.hosted(characters: "f", command: true) == .search)
        #expect(PlanKeys.hosted(characters: "k", command: true) == .palette)
        #expect(PlanKeys.hosted(characters: "M", command: true, shift: true) == .moveTo)
        #expect(PlanKeys.hosted(characters: "", up: true, command: false, option: true) == .moveUp)
        #expect(PlanKeys.hosted(characters: "", down: true, command: false, option: true) == .moveDown)
    }

    /// An app has its own tabs and its own "new": Bocka's own menus use these keys, the plan as a part does not.
    @Test func theAppsKeysAreLeftToTheApp() {
        for key in ["1", "2", "3", "n", "o", "q", "w", "c", "v", "x", "a"] {
            #expect(PlanKeys.hosted(characters: key, command: true) == nil, "Command-\(key)")
        }
        #expect(PlanKeys.hosted(characters: "n", command: true, shift: true) == nil)
        #expect(PlanKeys.hosted(characters: "z", command: true, option: true) == nil)
        #expect(PlanKeys.hosted(characters: "z", command: true, control: true) == nil)
        #expect(PlanKeys.hosted(characters: "z", command: false) == nil)
        #expect(PlanKeys.hosted(characters: "", up: true, command: false) == nil)
        #expect(PlanKeys.hosted(characters: "", up: true, command: true, option: true) == nil)
    }

    /// A field being edited keeps its own undo and its own Option-arrows.
    @Test func aFieldBeingEditedKeepsItsKeys() {
        #expect(PlanKeys.hosted(characters: "z", command: true, editingText: true) == nil)
        #expect(PlanKeys.hosted(characters: "z", command: true, shift: true, editingText: true) == nil)
        #expect(PlanKeys.hosted(characters: "", up: true, command: false, option: true, editingText: true) == nil)
        #expect(PlanKeys.hosted(characters: "f", command: true, editingText: true) == .search)
        #expect(PlanKeys.hosted(characters: "k", command: true, editingText: true) == .palette)
    }
}
