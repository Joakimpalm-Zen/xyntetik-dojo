import Foundation
import Testing
import XHSCore
@testable import XHSLinux

@Suite @MainActor struct CodexResumeTests {
    @Test func aMissingHookCanStillReopenTheExactLocalThread() throws {
        let bus = Bus(), roster = PaneRoster(bus: bus)
        let id = UUID().uuidString.lowercased()
        _ = bus.add(name: "worker", kind: .codex)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let state = dir.appendingPathComponent("panes.json")
        let pane = SavedPane(kind: .codex, host: "", directory: "", name: "worker", unrestricted: false, session: nil)
        #expect(CodexResume.recover("worker", bus: bus) { id })
        SavedPanes.save(roster.snapshot([pane]), to: state)
        let saved = try #require(SavedPanes.load(state).first)
        let words = Launcher.harnessWords(kind: saved.kind, paneName: saved.name, port: 7788,
                                          runnerModel: nil, session: saved.session)
        #expect(Array(words.prefix(3)) == [.literal("codex"), .literal("resume"), .literal(id)])
    }

    @Test func noLookupForKnownRemoteExitedOrOtherPanes() {
        let bus = Bus()
        for (name, kind, host) in [("known", HarnessKind.codex, ""), ("remote", .codex, "host"),
                                   ("ended", .codex, ""), ("other", .claude, "")] {
            _ = bus.add(name: name, kind: kind, host: host)
            if name == "known" { bus.setSession(name, UUID().uuidString) }
            if name == "ended" { bus.setState(name, .exited) }
            #expect(!CodexResume.recover(name, bus: bus) {
                Issue.record("Unexpected process lookup")
                return nil
            })
        }
    }
}

extension CodexResumeTests {
    @Test func onlyOneRolloutHeldByOurOwnCodexProcessCanBeUsed() throws {
        let fm = FileManager.default
        let proc = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: proc) }
        let process = proc.appendingPathComponent("42")
        let fds = process.appendingPathComponent("fd")
        try fm.createDirectory(at: fds, withIntermediateDirectories: true)
        let info = process.appendingPathComponent("fdinfo")
        try fm.createDirectory(at: info, withIntermediateDirectories: false)
        let exe = process.appendingPathComponent("exe").path
        let status = process.appendingPathComponent("status")
        let id = UUID().uuidString.lowercased()
        let prefix = "/test/sessions/2026/01/02/rollout-2026-01-02T03-04-05-"
        func session() -> String? { CodexResume.session(pid: 42, proc: proc.path, home: "/test") }
        func link(_ number: String, _ path: String) throws {
            try "flags:\t02102002\n".write(to: info.appendingPathComponent(number), atomically: true, encoding: .utf8)
            try fm.createSymbolicLink(atPath: fds.appendingPathComponent(number).path, withDestinationPath: path)
        }
        try fm.createSymbolicLink(atPath: exe, withDestinationPath: "/bin/codex")
        try "PPid:\t1\n".write(to: status, atomically: true, encoding: .utf8)
        try link("3", prefix + id + ".jsonl")
        #expect(session() == nil)
        try "PPid:\t\(getpid())\n".write(to: status, atomically: true, encoding: .utf8)
        #expect(session() == id)
        try "flags:\t02100000\n".write(to: info.appendingPathComponent("3"), atomically: true, encoding: .utf8)
        #expect(session() == nil)
        try "flags:\t02102002\n".write(to: info.appendingPathComponent("3"), atomically: true, encoding: .utf8)
        try link("8", "/test/sessions/index.jsonl")
        try "flags:\t20002102002\n".write(to: info.appendingPathComponent("3"), atomically: true, encoding: .utf8)
        #expect(session() == id)
        try link("4", "/elsewhere" + prefix + id + ".jsonl")
        try link("5", prefix + id + ".jsonl (deleted)")
        #expect(session() == id)
        try fm.removeItem(atPath: exe)
        try fm.createSymbolicLink(atPath: exe, withDestinationPath: "/bin/sh")
        #expect(session() == nil)
        try fm.removeItem(atPath: exe)
        try fm.createSymbolicLink(atPath: exe, withDestinationPath: "/bin/codex")
        try link("6", prefix + UUID().uuidString.lowercased() + ".jsonl")
        #expect(session() == nil)
        try fm.removeItem(at: fds.appendingPathComponent("6"))
        try fm.removeItem(at: fds.appendingPathComponent("3"))
        #expect(session() == nil)
        try link("7", prefix + String(repeating: "x", count: 36) + ".jsonl")
        #expect(session() == nil)
    }
}
