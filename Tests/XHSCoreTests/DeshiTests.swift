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

    @Test func deshiBusRequiresTheIdleComposer() {
        let idle = ["earlier output", "──────────────────", "❯ ", "──────────────────", "Deshi · local · ctx 1k/8k"]
        #expect(Composer.shown(kind: .deshi, lines: idle, cursorLine: nil) == true)
        #expect(Composer.shownEmpty(kind: .deshi, screen: idle.joined(separator: "\n")))
        #expect(Composer.shown(kind: .deshi, lines: Array(idle.dropLast()), cursorLine: nil) == false)
        var busy = idle
        busy[2] = "● working…"
        #expect(Composer.shown(kind: .deshi, lines: busy, cursorLine: nil) == false)
    }

    @Test func deshiOfflineMessageNamesDeshi() {
        let message = Launcher.runnerOfflinePlan(kind: .deshi).args.last ?? ""
        #expect(message.contains("add Deshi again"))
        #expect(!message.contains("add pi again"))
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

    @Test func runnerContextSaveLoadAndEffectiveFlags() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("context")

        #expect(RunnerContext.load(file) == "")
        RunnerContext.save("131072", to: file)
        #expect(RunnerContext.load(file) == "131072")
        #expect(RunnerContext.displayLabel(for: "131072", autoFlags: "-c 32768 --mlock") == "128k")
        #expect(RunnerContext.displayLabel(for: "", autoFlags: "-c 32768 --mlock") == "Auto (32k)")
        #expect(RunnerContext.effectiveFlags("-c 32768 --mlock", context: "131072") == "-c 131072 --mlock")
        #expect(RunnerContext.effectiveFlags("--kv q8 --mlock", context: "65536") == "--kv q8 --mlock -c 65536")
        #expect(RunnerContext.effectiveFlags("-c 32768 --mlock", context: "") == "-c 32768 --mlock")

        // Saving Auto clears the file; below-minimum values are rejected.
        RunnerContext.save("", to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        RunnerContext.save("4096", to: file)
        #expect(RunnerContext.load(file) == "")
    }

    @Test func runnerLocalOverrideLoadParkAndRestore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let localFile = dir.appendingPathComponent("local")
        try "file=/tmp/Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix.gguf\nargs=-c 167936 --kv q8\n"
            .write(to: localFile, atomically: true, encoding: .utf8)

        let loaded = try #require(RunnerLocalOverride.load(in: dir))
        #expect(loaded.active)
        #expect(loaded.id == "Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix")
        #expect(loaded.args == "-c 167936 --kv q8")

        RunnerLocalOverride.setActive(false, in: dir)
        let parked = try #require(RunnerLocalOverride.load(in: dir))
        #expect(!parked.active)
        #expect(!FileManager.default.fileExists(atPath: localFile.path))

        RunnerLocalOverride.setActive(true, in: dir)
        let restored = try #require(RunnerLocalOverride.load(in: dir))
        #expect(restored.active)
    }
}
