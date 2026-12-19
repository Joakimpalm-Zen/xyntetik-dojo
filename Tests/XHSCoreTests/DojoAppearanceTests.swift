import Foundation
import Testing
import XHSCore

@Suite struct DojoAppearanceTests {
    @Test func aNewWindowFollowsTheDesktopWithoutWriting() throws {
        let scratch = TestScratch("appearance")
        let path = StatePaths(root: scratch.url)
        #expect(DojoAppearance.load(from: path) == .system)
        #expect(!FileManager.default.fileExists(atPath: scratch.url.path))
        #expect(DojoAppearance.allCases.map(\.title) == ["Match system", "Light", "Dark"])
    }

    @Test func storesTheChoiceRatherThanTheCurrentSystemColor() throws {
        let scratch = TestScratch("appearance")
        let path = StatePaths(root: scratch.url)
        for choice in [DojoAppearance.dark, .light, .system] {
            try choice.save(to: path)
            #expect(DojoAppearance.load(from: path) == choice)
        }
        try Data("invalid".utf8).write(to: scratch.url.appendingPathComponent("appearance"))
        #expect(DojoAppearance.load(from: path) == .system)
    }
}
