import Foundation
import Testing
@testable import XHSCore

/// D80: one key sends what the owner has typed right away, in every harness. Each takes it on a key of its
/// own, so the bus writes that key. Tried on live panes with a long answer running: Claude Code 2.1.347 keeps
/// an Enter until the answer ends and takes Ctrl-X Ctrl-S at once; Codex 0.177.4 takes Enter within the answer.
@MainActor struct SendNowTests {
    private func pane(_ kind: HarnessKind, _ state: PaneState) -> (Bus, MockIO) {
        let bus = Bus(), io = MockIO(kind: kind)
        bus.agySettings = URL(fileURLWithPath: "/nonexistent/settings.json")   // never this machine's own
        _ = bus.add(name: "p", kind: kind, io: io)
        bus.setState("p", state)
        return (bus, io)
    }

    @Test(arguments: [(HarnessKind.claude, "\u{18}\u{13}"), (.codex, "\r"), (.agy, "\u{1b}m"), (.pi, "\r"), (.deshi, "\r")])
    func aBusyHarnessGetsItsOwnKey(_ kind: HarnessKind, _ keys: String) {
        let (bus, io) = pane(kind, .running)
        #expect(bus.sendNow("p"))
        #expect(io.typed == keys)
    }

    /// agy's Alt-M is the opposite of its Queued Messages setting, which only matters while it works.
    @Test(arguments: [HarnessKind.codex, .agy, .pi, .deshi, .shell])
    func anIdlePaneGetsEnter(_ kind: HarnessKind) {
        let (bus, io) = pane(kind, .idle)
        #expect(bus.sendNow("p"))
        #expect(io.typed == "\r")
    }

    /// Alt-M does the opposite of agy's Queued Messages setting, so with Send Immediately chosen the key that
    /// sends now is Enter. agy's own file says which, read as the key is pressed, since it can change while agy runs.
    @Test(arguments: [(#"{"queuedMessages": "send-immediately"}"#, "\r"), (#"{"queuedMessages": "queue"}"#, "\u{1b}m"),
                      (#"{"model": "any"}"#, "\u{1b}m"), ("not json", "\u{1b}m")])
    func agysOwnSettingChoosesTheKey(_ settings: String, _ keys: String) throws {
        let (bus, io) = pane(.agy, .running)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        bus.agySettings = file
        #expect(bus.sendNow("p"))
        #expect(io.typed == "\u{1b}m", "no file: agy's default")
        io.written = []
        try settings.write(to: file, atomically: true, encoding: .utf8)
        #expect(bus.sendNow("p"))
        #expect(io.typed == keys)
        #expect(try String(contentsOf: file, encoding: .utf8) == settings, "read only")
    }

    /// The file is this machine's; an agy on a host has its own, which Dojo does not read.
    @Test func anAgyOnAHostIsTakenToHaveTheDefault() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("agy-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try #"{"queuedMessages": "send-immediately"}"#.write(to: file, atomically: true, encoding: .utf8)
        let bus = Bus(), io = MockIO(kind: .agy)
        bus.agySettings = file
        _ = bus.add(name: "p", kind: .agy, host: "user@box", io: io)
        bus.setState("p", .running)
        #expect(bus.sendNow("p"))
        #expect(io.typed == "\u{1b}m")
    }

    /// At a permission prompt an Enter could be an approval, and a pane that has ended takes nothing.
    @Test(arguments: [PaneState.prompt, .exited])
    func nothingIsTypedAtAPromptOrIntoAnEndedPane(_ state: PaneState) {
        for kind in HarnessKind.allCases {
            let (bus, io) = pane(kind, state)
            #expect(!bus.sendNow("p"))
            #expect(io.written.isEmpty)
        }
    }

    @Test func theModelServerTakesNoMessages() {
        let (bus, io) = pane(.runner, .running)
        #expect(!bus.sendNow("p"))
        #expect(io.written.isEmpty)
        #expect(!bus.sendNow("nobody"))
    }

    /// The key is the owner's own submission: in a shell, where Enter is the proof, the draft is gone.
    @Test func itCountsAsTheOwnersSubmission() {
        let (bus, io) = pane(.shell, .running)
        bus.noteOwnerInput("p", .text)
        #expect(bus.info("p")?.draft == true)
        #expect(bus.sendNow("p"))
        #expect(bus.info("p")?.draft == false)
        #expect(io.typed == "\r")
    }
}
