import Foundation
import Testing
@testable import XHSCore

@Suite struct DeshiTests {
    @Test func deshiKindFlagsPermissionsAndLegacyDecoding() throws {
        #expect(HarnessKind.deshi.isAgent)
        #expect(HarnessKind.deshi.usesRunner)
        #expect(HarnessKind.pi.usesRunner)
        #expect(!HarnessKind.claude.usesRunner)
        #expect(HarnessKind.deshi.title == "Deshi")
        #expect(HarnessKind.deshi.rawValue == "deshi")

        #expect(Permissions.canAsk(.deshi))
        #expect(!Permissions.unrestricted(.deshi, ticked: false))
        #expect(Permissions.unrestricted(.deshi, ticked: true))

        // Saved pane/preference files created before the rename decode "harness" as .deshi.
        #expect(HarnessKind.fromSaved("harness") == .deshi)
        #expect(HarnessKind.fromSaved("deshi") == .deshi)
        let decoded = try JSONDecoder().decode(HarnessKind.self, from: Data("\"harness\"".utf8))
        #expect(decoded == .deshi)
    }

    @Test func deshiLaunchWords() {
        let words = Launcher.harnessWords(
            kind: .deshi,
            paneName: "deshi-1",
            port: 7788,
            runnerModel: "kvist-14b",
            unrestricted: true,
            session: "sess-123"
        )
        let literals = words.compactMap { word -> String? in
            if case .literal(let s) = word { return s }
            return nil
        }
        #expect(literals.first == "deshi")
        #expect(literals.contains("--model"))
        #expect(literals.contains("kvist-14b"))
        #expect(literals.contains("--session-id"))
        #expect(literals.contains("sess-123"))
        #expect(literals.contains("--dangerously-skip-permissions"))
        #expect(literals.contains("--append-system-prompt"))
    }
}
