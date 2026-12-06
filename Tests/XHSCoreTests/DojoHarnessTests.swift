import Testing
@testable import XHSCore

@Suite struct DojoHarnessTests {
    @Test func harnessKindFlagsAndPermissions() {
        #expect(HarnessKind.harness.isAgent)
        #expect(HarnessKind.harness.usesRunner)
        #expect(HarnessKind.pi.usesRunner)
        #expect(!HarnessKind.claude.usesRunner)
        #expect(HarnessKind.harness.title == "Harness")

        #expect(Permissions.canAsk(.harness))
        #expect(!Permissions.unrestricted(.harness, ticked: false))
        #expect(Permissions.unrestricted(.harness, ticked: true))
    }

    @Test func harnessLaunchWords() {
        let words = Launcher.harnessWords(
            kind: .harness,
            paneName: "harness-1",
            port: 7788,
            runnerModel: "kvist-14b",
            unrestricted: true,
            session: "sess-123"
        )
        let literals = words.compactMap { word -> String? in
            if case .literal(let s) = word { return s }
            return nil
        }
        #expect(literals.first == "dojo-harness")
        #expect(literals.contains("--model"))
        #expect(literals.contains("kvist-14b"))
        #expect(literals.contains("--session-id"))
        #expect(literals.contains("sess-123"))
        #expect(literals.contains("--dangerously-skip-permissions"))
        #expect(literals.contains("--append-system-prompt"))
    }
}
