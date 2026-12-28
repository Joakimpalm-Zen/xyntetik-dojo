import AppKit
import SwiftTerm
import Testing
@testable import XHSApp
import XHSCore

/// D81: Cmd-V pastes in every pane. Text goes in as a bracketed paste. With only an image on the clipboard
/// there is no text to send: Claude and agy look for the image themselves when a paste comes in empty; Codex
/// and pi do not, and take it on their own Ctrl-V. Each test has a clipboard of its own, never the owner's.
@Suite(.serialized) @MainActor struct PasteTests {
    private func board(_ fill: (NSPasteboard) -> Void) -> NSPasteboard {
        let board = NSPasteboard(name: .init("dojo-test-\(UUID().uuidString)"))
        board.clearContents()
        fill(board)
        return board
    }

    private func picture() -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        return rep.representation(using: .png, properties: [:])!
    }

    /// What Cmd-V's action sends to the program in a pane with bracketed paste on, as every harness has it.
    private func sent(_ kind: HarnessKind, host: String = "", from board: NSPasteboard, modes: String = "") async -> String {
        _ = NSApplication.shared
        let pane = TerminalPane(name: "p")
        pane.clipboard = board
        pane.imagePaste = ImagePaste.of(kind, host: host)
        pane.show(Array(("\u{1b}[?2004h" + modes).utf8))
        var bytes: [UInt8] = []
        pane.onSend = { bytes += $0 }
        pane.paste(self)
        // SwiftTerm hands a paste on in a later turn of the main queue
        for _ in 0..<100 where bytes.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
        return String(decoding: bytes, as: UTF8.self)
    }

    @Test(arguments: [HarnessKind.claude, .codex, .agy, .pi, .deshi, .shell])
    func textIsPastedInEveryPane(_ kind: HarnessKind) async {
        let text = board { $0.setString("two\nlines", forType: .string) }
        defer { text.releaseGlobally() }
        #expect(await sent(kind, from: text).hasPrefix("\u{1b}[200~two"))
        #expect(await sent(kind, from: text).hasSuffix("lines\u{1b}[201~"))
    }

    @Test func textWinsOverAnImageOfIt() async {
        let both = board { $0.setString("cell", forType: .string); $0.setData(picture(), forType: .png) }
        defer { both.releaseGlobally() }
        #expect(await sent(.codex, from: both) == "\u{1b}[200~cell\u{1b}[201~")
    }

    @Test func anImageAloneIsAskedForTheWayEachHarnessTakesIt() async {
        let image = board { $0.setData(picture(), forType: .png) }
        defer { image.releaseGlobally() }
        let empty = "\u{1b}[200~\u{1b}[201~"
        #expect(await sent(.claude, from: image) == empty)
        #expect(await sent(.agy, from: image) == empty)
        #expect(await sent(.codex, from: image) == "\u{16}")
        #expect(await sent(.pi, from: image) == "\u{16}")
        #expect(await sent(.deshi, from: image) == "\u{16}")
        #expect(await sent(.deshi, host: "user@box", from: image) == empty)
        // the harness on a host would look at that host's clipboard
        #expect(await sent(.codex, host: "user@box", from: image) == empty)
    }

    /// Codex and pi turn the kitty keyboard protocol on, and then read Ctrl-V only in its form.
    @Test func inTheKittyProtocolTheKeyIsWrittenInItsForm() async {
        let image = board { $0.setData(picture(), forType: .png) }
        defer { image.releaseGlobally() }
        let bytes = await sent(.codex, from: image, modes: "\u{1b}[>7u")
        #expect(bytes.hasPrefix("\u{1b}[118;5"), "\(bytes.debugDescription)")
        #expect(!bytes.contains("\u{16}"))
    }

    @Test func anEmptyClipboardSendsNoKey() async {
        let nothing = board { _ in }
        defer { nothing.releaseGlobally() }
        #expect(await !sent(.codex, from: nothing).contains("\u{16}"))
    }

    /// Ctrl-V is the harness's own key: Dojo passes it on and pastes nothing.
    @Test func ctrlVGoesToTheHarness() throws {
        _ = NSApplication.shared
        let pane = TerminalPane(name: "p")
        let text = board { $0.setString("not this", forType: .string) }
        defer { text.releaseGlobally() }
        pane.clipboard = text
        var bytes: [UInt8] = []
        pane.onSend = { bytes += $0 }
        pane.keyDown(with: try #require(TerminalPane.controlV(.keyDown)))
        #expect(bytes == [0x16])
    }
}
