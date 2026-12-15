import AppKit
import SwiftTerm
import XHSCore

/// How a harness takes an image from the clipboard, when Cmd-V finds no text there (D81).
enum ImagePaste {
    /// The program looks at the clipboard itself when a paste comes in empty (Claude, agy), or takes no
    /// images from it (Deshi, a shell).
    case emptyPaste
    /// It ignores an empty paste and takes the image on its own Ctrl-V (Codex, pi).
    case controlV

    /// A harness on a host would look at that host's clipboard, so there the paste stays empty.
    static func of(_ kind: HarnessKind, host: String) -> ImagePaste {
        host.isEmpty && (kind == .codex || kind == .pi) ? .controlV : .emptyPaste
    }
}

/// One terminal: a SwiftTerm view with its own pty process, readable and writable by the bus.
///
/// The pane owns the process itself so that every byte from the harness passes `dataReceived` on its way
/// to the screen: SwiftTerm's own LocalProcessTerminalView feeds the screen through a private adapter and
/// never calls that method on a subclass.
@MainActor
final class TerminalPane: TerminalView, PaneIO {
    /// The font every pane starts with: SF Mono Regular at 10.5 points, drawn with font smoothing. The owner
    /// picked it on 2026-11-06 from a sheet of seven standard fonts, each rendered by this app off screen with
    /// and without smoothing (cell G2). Three earlier settings chosen from offline measurements each looked
    /// wrong on the screen, so change this only from a new sheet of real renders, never from numbers alone.
    ///
    /// The half point is for the grid: SwiftTerm snaps a cell to whole pixels, and at 10.5 points a letter is
    /// 12.98 pixels wide on a Retina screen in a 13 pixel cell. At 11 points it would stand 2.9% apart.
    /// Cmd-plus, Cmd-minus and Cmd-0 change every pane's size while the app runs; the size is not kept
    /// between launches.
    static let defaultFont = font(ofSize: 10.5)
    /// The distance between rows as a multiple of the font's line height: 15 points at the default size.
    static let rowSpacing: CGFloat = 1.2

    /// The pane font at `size`.
    static func font(ofSize size: CGFloat) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
    }

    /// The pane's name on the bus; a rename changes it.
    var paneName: String
    /// Called on the main thread when the process ends, with its exit code.
    var onExit: ((Int32?) -> Void)?
    /// Called with what each batch of the owner's keystrokes did to the composer.
    var onOwnerInput: ((Bus.OwnerKey) -> Void)?
    /// Called with the bytes the owner's keys and pastes send to the program; a test reads them.
    var onSend: (([UInt8]) -> Void)?
    /// Where Cmd-V reads from; a test gives the pane one of its own, so the owner's is left alone.
    var clipboard = NSPasteboard.general
    /// How the program in this pane takes an image from the clipboard (D81).
    var imagePaste = ImagePaste.emptyPaste
    /// Called each time the pane arrives in a window, as a move between the grid and a tab does.
    var onLanded: (() -> Void)?
    /// Number of times this view has been attached to a non-nil window.
    private(set) var windowAttachCount = 0
    private var process: LocalProcess!

    /// D19: the pane's own pointer methods, added once for the class (see `PanePointer`).
    private static let pointer: Void = PanePointer.install(on: TerminalPane.self)

    init(name: String) {
        paneName = name
        _ = TerminalPane.pointer
        super.init(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        // With font smoothing, as in the cell the owner picked: see `defaultFont`.
        fontSmoothing = true
        setTextSize(TerminalPane.defaultFont.pointSize)
        applyTheme()
        terminalDelegate = self
        process = LocalProcess(delegate: self, dispatchQueue: .main)
        // Files and folders dropped from the Finder: their paths land in the composer, as in Terminal.app.
        registerForDraggedTypes([.fileURL])
    }

    /// The pane font at `size`, with its rows.
    func setTextSize(_ size: CGFloat) {
        font = TerminalPane.font(ofSize: size)
        lineSpacing = TerminalFont.lineSpacing(font: font, spacing: TerminalPane.rowSpacing)
    }

    // MARK: dropped files

    private static let fileURLs: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    /// A drag of files is taken; a drag of anything else (a pane header, which swaps panes) passes on to the view behind.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.canReadObject(forClasses: [NSURL.self], options: TerminalPane.fileURLs) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: TerminalPane.fileURLs) as? [URL],
              !urls.isEmpty else { return false }
        window?.makeFirstResponder(self)
        // Through the delegate, like typed keys: the bus learns the owner has unsent text here.
        send(txt: Delivery.droppedPaths(urls.map(\.path)))
        return true
    }

    // MARK: paste

    /// Cmd-V (the Edit menu's Paste) in every pane. Ctrl-V is not Dojo's: it goes to the harness as typed.
    override func paste(_ sender: Any) {
        let text = clipboard.string(forType: .string) ?? ""
        if text.isEmpty, imagePaste == .controlV, clipboard.canReadObject(forClasses: [NSImage.self]),
           let down = TerminalPane.controlV(.keyDown), let up = TerminalPane.controlV(.keyUp) {
            keyDown(with: down)
            keyUp(with: up)
            return
        }
        pasteText(text)
    }

    /// Ctrl-V as AppKit reports it, for the terminal to write in the form the program asked for.
    static func controlV(_ type: NSEvent.EventType) -> NSEvent? {
        NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .control, timestamp: 0, windowNumber: 0, context: nil,
                         characters: "\u{16}", charactersIgnoringModifiers: "v", isARepeat: false, keyCode: 9)
    }

    /// Paper, Novel's ink and Novel's sixteen colours for the terminal.
    private func applyTheme() {
        nativeBackgroundColor = Theme.terminalPaper
        nativeForegroundColor = Theme.terminalInk
        installColors(Theme.ansi.map { rgb in
            SwiftTerm.Color(red: UInt16((rgb >> 16) & 0xFF) * 257, green: UInt16((rgb >> 8) & 0xFF) * 257, blue: UInt16(rgb & 0xFF) * 257)
        })
        minimumContrastRatio = Theme.minimumContrast
        caretColor = Theme.teal
        selectedTextBackgroundColor = Theme.teal.withAlphaComponent(0.35)
        paintBand()
    }

    /// Out of focus the ground goes one step down, and the bands already on the screen with it. Text stays at
    /// `Theme.minimumContrast` against the new ground.
    var dimmed = false {
        didSet {
            guard dimmed != oldValue else { return }
            nativeBackgroundColor = dimmed ? Theme.terminalPaperDimmed : Theme.terminalPaper
            onGround?(nativeBackgroundColor)
            paintBand()
        }
    }

    /// Told the terminal's new ground when `dimmed` changes it, so the card around the terminal (its inset)
    /// stays in the same paper as the terminal and never frames it in another.
    var onGround: ((NSColor) -> Void)?

    /// The band is a palette entry, and SwiftTerm sets one only through the stream, so it goes in between
    /// sequences and never inside one: with the parser busy it waits for the end of a later chunk. Colour
    /// must never cost output.
    private func paintBand() {
        bandWaiting = !parser.isAtRest
        guard !bandWaiting else { return }
        let shade = dimmed ? Theme.shadeDimmed : Theme.shade
        feed(byteArray: Repaint.band(red: shade.red, green: shade.green, blue: shade.blue)[...])
        lastBandPaint = clock()
        bandPaints += 1
    }

    /// D27: the band goes in again while output flows, at most once per interval and only between sequences.
    /// Since Claude Code 2.1.322, panes showed xterm's brown in the band's slot until a focus change, and the
    /// stream carried none of the resets `Repaint.touchesPalette` looks for. SwiftTerm cannot be asked for a
    /// palette entry from here, and it rebuilds all 256 when a default colour changes, so the slot is set again
    /// by time rather than by a sign in the stream. Each set redraws the whole pane once.
    static let bandInterval: TimeInterval = 1
    /// The clock the interval is read from; a test moves it.
    var clock: () -> Date = Date.init
    /// When the band last went in, and how many times; for the interval and for tests.
    private(set) var lastBandPaint = Date.distantPast
    private(set) var bandPaints = 0

    required init?(coder: NSCoder) { fatalError("not used") }

    // MARK: the process

    func startProcess(executable: String, args: [String], environment: [String]?, execName: String?, currentDirectory: String?) {
        process.startProcess(executable: executable, args: args, environment: environment, execName: execName,
                             currentDirectory: currentDirectory)
    }

    func terminate() {
        process.terminate()
    }

    private func windowSize() -> winsize {
        let dimensions = terminalDimensions
        return winsize(ws_row: UInt16(dimensions.rows), ws_col: UInt16(dimensions.cols),
                       ws_xpixel: UInt16(bounds.width), ws_ypixel: UInt16(bounds.height))
    }

    // MARK: PaneIO

    func write(_ bytes: [UInt8]) {
        process.send(data: bytes[...])
    }

    func screenText() -> String {
        String(decoding: getBufferAsData(), as: UTF8.self)
    }

    /// Only the visible rows: cheap enough to take once a second for every pane, unlike the whole buffer.
    func visibleText() -> String {
        visibleRowsText(0..<terminalDimensions.rows).joined(separator: "\n")
    }

    var bracketedPasteEnabled: Bool {
        terminalInputStateSnapshot()?.bracketedPasteMode ?? false
    }

    var columns: Int { terminalDimensions.cols }

    /// For the screen's rows and `last` rows of the scrollback before them, how many cells each uses up to
    /// its last character that is not a blank (D35.4). The terminal's own count: a wide character fills two
    /// cells, a flag is two characters in one cell of two, a mark sits in the cell of its letter. These are
    /// the last rows of `screenText()`, row for row, but up to the width only: SwiftTerm 1.99.1 copies a row's
    /// cells no further than that (TerminalContentSnapshot), and the stored row that `screenText()` reads
    /// whole, past the edge after a narrowing, is not public. So the text and these counts are two calls.
    func usedCells(last: Int) -> [Int]? {
        guard let snapshot = terminalContentSnapshot(region: .history(maximumScrollbackRows: max(last, 0))) else { return nil }
        return snapshot.rows.map { row in
            row.cells.lastIndex { !$0.text.isEmpty && $0.text != "\u{0}" && $0.text != " " }.map { $0 + max(row.cells[$0].width, 1) } ?? 0
        }
    }

    /// The live screen in one step: the rows as the terminal holds them, with a row it wrapped joined to the
    /// one it continues, and the line the cursor is on. The bus reads this just before it types (D35.1).
    func liveScreen() -> PaneScreen {
        guard let snapshot = terminalContentSnapshot(region: .history(maximumScrollbackRows: 0)) else {
            return PaneScreen(lines: screenText().components(separatedBy: "\n"))
        }
        let columns = snapshot.inputState.dimensions.cols
        var lines: [String] = []
        var cursorLine: Int?
        var open = 0   // the columns the row before left unwritten at its right edge
        for row in snapshot.rows {
            if row.isWrapped, let line = lines.popLast() {
                // The row before ran to the right edge: put back the blanks the copy trimmed off its end.
                // They are counted in columns, not in characters, since a wide character fills two. One
                // column left open before a wide character is where that character did not fit, not a blank.
                let blanks = open == 1 && row.cells.first?.width == 2 ? 0 : open
                lines.append(line + String(repeating: " ", count: blanks) + row.text)
            } else {
                lines.append(row.text)
            }
            let written = row.cells.lastIndex { !$0.text.isEmpty && $0.text != "\u{0}" }.map { $0 + max(row.cells[$0].width, 1) } ?? 0
            open = written == 0 ? 0 : max(columns - written, 0)
            if row.absoluteRow == snapshot.cursorRow { cursorLine = lines.count - 1 }
        }
        return PaneScreen(lines: lines, cursorLine: cursorLine, alternate: snapshot.inputState.isAlternateBuffer)
    }

    /// A click focuses the pane. With the Metal surface up the click lands on the GPU layer's view, which
    /// takes no focus, so AppKit would not move the first responder here by itself; a pane that lost focus
    /// (a swap re-parents it) would then never take keys again.
    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== self { window?.makeFirstResponder(self) }
        super.mouseDown(with: event)
    }

    /// Frames are drawn on the GPU: a harness repaints its whole screen many times a second, which the
    /// CoreGraphics path draws on the main thread, glyph by glyph. SwiftTerm leaves Metal off by default.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            windowAttachCount &+= 1
            if !isUsingMetalRenderer { try? setUseMetal(true) }
            onLanded?()
        }
    }

    // MARK: bytes from the harness

    /// Bytes from the harness that might be the start of a `[from: <name>]` tag, held for the next chunk.
    private var carry: [UInt8] = []
    /// A control sequence cut off at the end of a chunk, held for the next.
    private var sequenceCarry: [UInt8] = []
    private var flush: DispatchWorkItem?
    /// The end of the last chunk, for a palette reset cut in two.
    private var paletteTail: [UInt8] = []

    /// Where the bytes fed so far leave the terminal's parser.
    private var parser = ParserRest()
    /// A band colour that could not go in yet.
    private(set) var bandWaiting = false

    /// To the screen, and the band's colour back if a reset took it away.
    private func present(_ bytes: [UInt8]) {
        feed(byteArray: bytes[...])
        parser.advance(bytes)
        let seen = paletteTail + bytes
        paletteTail = Array(seen.suffix(Repaint.paletteMarkLength - 1))
        let due = clock().timeIntervalSince(lastBandPaint) >= TerminalPane.bandInterval
        if bandWaiting || Repaint.touchesPalette(seen) || (due && parser.isAtRest) { paintBand() }
    }

    /// `Theme.brand` as a terminal colour code.
    private static let tagColor = Highlight.foreground(red: 0x0B, green: 0x5E, blue: 0x54)

    /// On the way from the harness to the screen, a white background becomes the paper shade and every
    /// `[from: <name>]` tag is wrapped in the Xyntetik green.
    func show(_ bytes: [UInt8]) {
        flush?.cancel()
        let repainted = Repaint.apply(bytes, carry: &sequenceCarry)
        let out = Highlight.tagged(repainted, carry: &carry, color: TerminalPane.tagColor)
        if !out.isEmpty { present(out) }
        if !carry.isEmpty || !sequenceCarry.isEmpty {
            // A chunk ended inside a possible tag or sequence; if nothing follows at once, show the bytes as they are.
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                // Stream order: the tag carry holds the end of the repainted output, the sequence carry
                // the raw tail after it.
                let held = self.carry + self.sequenceCarry
                self.sequenceCarry = []
                self.carry = []
                if !held.isEmpty { self.present(held) }
            }
            flush = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
        }
    }
}

// The process delivers on the main queue (see init), so these run on the main actor.
extension TerminalPane: LocalProcessDelegate {
    nonisolated func dataReceived(slice: ArraySlice<UInt8>) {
        MainActor.assumeIsolated { show(Array(slice)) }
    }

    nonisolated func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { onExit?(exitCode) }
    }

    nonisolated func getWindowSize() -> winsize {
        if Thread.isMainThread { return MainActor.assumeIsolated { windowSize() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { windowSize() } }
    }
}

extension TerminalPane: TerminalViewDelegate {
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        onOwnerInput?(OwnerInput.key(data))
        onSend?(Array(data))
        process.send(data: data)
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        var size = windowSize()
        process.updateWindowSize(&size)
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) { TerminalView.openDefaultLink(link) }
    func bell(source: TerminalView) { NSSound.beep() }

    func clipboardCopy(source: TerminalView, content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func clipboardRead(source: TerminalView) -> Data? {
        NSPasteboard.general.string(forType: .string)?.data(using: .utf8)
    }

    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
