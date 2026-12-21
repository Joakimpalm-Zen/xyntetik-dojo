import CDojoUI
import Foundation
import SwiftTerm
import XHSCore

/// One terminal on Linux: a VTE widget for the eyes, and SwiftTerm's terminal with no view for the bus.
///
/// The pane owns the process, as the Mac's does, so every byte from the harness passes `show` on its way
/// to the screen. The same bytes go to both terminals. The bus reads the screen from SwiftTerm's, the one
/// its rules for a composer were written against (D35.1), so they hold here as they do on the Mac. VTE
/// answers the program's queries; SwiftTerm's answers are dropped, or the program would hear each twice.
@MainActor
final class LinuxPane: PaneIO {
    /// The pane's name on the bus; a rename changes it.
    var paneName: String
    let kind: HarnessKind
    /// Called when the process ends, with its exit code.
    var onExit: ((Int32?) -> Void)?
    /// Called with what each batch of the owner's keystrokes did to the composer.
    var onOwnerInput: ((Bus.OwnerKey) -> Void)?
    /// Ctrl-Enter (D80).
    var onSendNow: (() -> Void)?
    /// The header's close button.
    var onClose: (() -> Void)?
    var onFocused: (() -> Void)?
    /// A new name typed in the header: a message when the name is not usable, nil when the pane has it.
    var onRename: ((String) -> String?)?
    /// Another pane's header was dropped on this one.
    var onSwap: ((LinuxPane) -> Void)?
    /// The name's menu asks what to offer: whether the pane is an agent, the coordinator, a worker, and for
    /// a worker every other pane and those it may read.
    var onMenu: (() -> (agent: Bool, coordinator: Bool, worker: Bool, others: [String], reads: [String]))?
    /// The menu's choices: this pane is the coordinator or no pane is; this worker may read another or not.
    var onCoordinator: ((Bool) -> Void)?
    var onSetRead: ((String, Bool) -> Void)?
    /// A local Deshi pane and the workspace it was opened in.
    var review: (() -> (Bus, DeshiReview, String)?)?
    var onDecision: ((UUID, DeshiApproval.Choice?) -> Void)?
    private var shownRequest: UUID?
    private var reading: Task<Void, Never>?
    private var onIssue: (() -> Void)?
    /// A remote agent's Reopen button.
    var onReopen: (() -> Void)?
    /// The program in the pane put text on the clipboard (OSC 52).
    var onClipboard: ((String) -> Void)?

    /// The widget, nil once the pane has left the window.
    private var ui: OpaquePointer?
    private let screen: Screen
    private var process: LocalProcess!
    var processID: Int32 { process.shellPid }

    init(app: OpaquePointer, name: String, kind: HarnessKind, local: Bool) {
        paneName = name
        self.kind = kind
        screen = Screen()
        screen.pane = self
        process = LocalProcess(delegate: screen, dispatchQueue: .main)
        var callbacks = DojoPaneCallbacks()
        callbacks.ctx = Unmanaged.passUnretained(self).toOpaque()
        callbacks.input = { ctx, bytes, length in
            guard let ctx, let bytes, length > 0 else { return }
            let typed = Array(UnsafeBufferPointer(start: UnsafeRawPointer(bytes).assumingMemoryBound(to: UInt8.self), count: length))
            MainActor.assumeIsolated { LinuxPane.from(ctx).typed(typed) }
        }
        callbacks.studio = { ctx, action, text in
            guard let ctx, let text else { return }
            let draft = String(cString: text)
            MainActor.assumeIsolated { LinuxPane.from(ctx).studioAction(action, draft) }
        }
        callbacks.send_now = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onSendNow?() }
        }
        callbacks.resized = { ctx, columns, rows in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).resized(columns: Int(columns), rows: Int(rows)) }
        }
        callbacks.close = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onClose?() }
        }
        callbacks.focused = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onFocused?() }
        }
        callbacks.dropped = { ctx, paths in
            guard let ctx, let paths else { return }
            let list = String(cString: paths).split(separator: "\n").map(String.init)
            // Like typed keys: the bus learns the owner has unsent text here.
            MainActor.assumeIsolated { LinuxPane.from(ctx).typed(Array(Delivery.droppedPaths(list).utf8)) }
        }
        callbacks.rename = { ctx, name in
            guard let ctx, let name else { return nil }
            let wanted = String(cString: name)
            let trouble = MainActor.assumeIsolated { LinuxPane.from(ctx).onRename?(wanted) }
            return trouble.flatMap { strdup($0) }
        }
        callbacks.swap_with = { ctx, other in
            guard let ctx, let other else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onSwap?(LinuxPane.from(other)) }
        }
        callbacks.menu = { ctx, menu in
            guard let ctx, let menu else { return }
            MainActor.assumeIsolated {
                guard let offer = LinuxPane.from(ctx).onMenu?() else { return }
                menu.pointee.agent = offer.agent ? 1 : 0
                menu.pointee.coordinator = offer.coordinator ? 1 : 0
                menu.pointee.worker = offer.worker ? 1 : 0
                menu.pointee.others = strdup(offer.others.joined(separator: "\n"))
                menu.pointee.reads = strdup(offer.reads.joined(separator: "\n"))
            }
        }
        callbacks.coordinator = { ctx, make in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onCoordinator?(make != 0) }
        }
        callbacks.set_read = { ctx, other, allowed in
            guard let ctx, let other else { return }
            let name = String(cString: other)
            MainActor.assumeIsolated { LinuxPane.from(ctx).onSetRead?(name, allowed != 0) }
        }
        callbacks.decide = { ctx, key, button in
            guard let ctx, let key, let id = UUID(uuidString: String(cString: key)) else { return }
            MainActor.assumeIsolated {
                let pane = LinuxPane.from(ctx)
                guard pane.shownRequest == id else { return }
                switch button {
                case 1: pane.onDecision?(id, .once)
                case 0: pane.onDecision?(id, .deny)
                default: pane.onDecision?(id, nil)
                }
            }
        }
        callbacks.activity = { ctx, diffs in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).activity(diffs) }
        }
        callbacks.issue = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onIssue?() }
        }
        callbacks.reopen = { ctx in
            guard let ctx else { return }
            MainActor.assumeIsolated { LinuxPane.from(ctx).onReopen?() }
        }
        ui = dojo_pane_new(app, kind.rawValue, local ? 1 : 0, callbacks)
    }

    private nonisolated static func from(_ ctx: UnsafeMutableRawPointer) -> LinuxPane {
        Unmanaged<LinuxPane>.fromOpaque(ctx).takeUnretainedValue()
    }

    weak var studioBus: Bus?
    private var queued: String?
    private var awaitingReply = false
    private var sending = false
    private var lastState = PaneState.starting

    private var activityGroup = StudioActivity()

    func receive(_ entry: StudioEntry) {
        guard let ui else { return }
        activityGroup.record(entry)
        switch entry.kind {
        case .reply:
            awaitingReply = false
            dojo_studio_entry(ui, 1, entry.text)
        case .tool:
            dojo_studio_activity(ui, activityGroup.title, activityGroup.details, activityGroup.replacing ? 1 : 0)
        case .peer: dojo_studio_entry(ui, 3, entry.text)
        }
    }

    private func studioAction(_ action: Int32, _ text: String) {
        guard let ui, let bus = studioBus, let info = bus.info(paneName) else { return }
        switch action {
        case 1:
            if sending { bus.cancelStudioSend(paneName) }
            if queued != nil {
                queued = nil
                dojo_studio_status(ui, "Queue cancelled. Draft kept.", 0, 0, 0)
            }
        case 2:
            if info.state == .running { typed([3]) }
        default:
            guard !sending, queued == nil else { return }
            if info.state == .running || (awaitingReply && info.state == .idle) {
                queued = text
                dojo_studio_status(ui, "Queued for the next turn. Esc to cancel.", 1, 0, 0)
            } else {
                submitStudio(text)
            }
        }
    }

    private func studioTransition(_ state: PaneState) {
        guard let ui, state != lastState else { return }
        lastState = state
        if state == .idle && awaitingReply {
            // An unhooked CLI eventually goes quiet. Do not lose its output or
            // keep a draft locked forever. SessionStart can also look idle.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.awaitingReply, self.lastState == .idle,
                      self.studioBus?.hasOpenTurn(self.paneName) == false else { return }
                self.showUnreportedTurn()
            }
        }
        if state == .prompt || state == .exited || state == .starting {
            queued = nil
            dojo_studio_status(ui, "Check Terminal. Draft kept.", 0, 0, 0)
        }
    }

    private func showUnreportedTurn() {
        guard let ui else { return }
        awaitingReply = false
        queued = nil
        dojo_studio_status(ui, "No reply hook. Check Terminal.", 0, 0, 1)
    }

    // Codex can report SessionStart between Enter and UserPromptSubmit.
    // Only the actual end hook can release a queued draft.
    func studioTurnEnded() {
        activityGroup = StudioActivity()
        if awaitingReply {
            showUnreportedTurn()
        } else if let text = queued {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self, self.queued == text, self.lastState == .idle else { return }
                self.queued = nil
                self.submitStudio(text)
            }
        }
    }

    private func submitStudio(_ text: String) {
        guard let ui, let bus = studioBus else { return }
        sending = true
        dojo_studio_status(ui, "Checking Terminal…", 1, 0, 0)
        bus.studioSend(paneName, text: text) { [weak self] result in
            guard let self, let ui = self.ui else { return }
            self.sending = false
            switch result {
            case .submitted:
                let command = text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("/")
                self.awaitingReply = !command
                self.activityGroup = StudioActivity()
                dojo_studio_entry(ui, 0, text)
                dojo_studio_status(ui, "", 0, 1, command ? 1 : 0)
            case .inspectTerminal:
                dojo_studio_status(ui, "Enter held. Check the paste in Terminal before retrying.", 0, 0, 1)
            case .refused(let why):
                dojo_studio_status(ui, why, 0, 0, 0)
            }
        }
    }

    func terminate() { process.terminate() }

    /// Out of the window, and its process ended.
    func remove() {
        onExit = nil
        reading?.cancel()
        process.terminate()
        if let ui { dojo_pane_remove(ui) }
        ui = nil
    }

    func showRequest(_ card: DeshiApproval?, workspace: String) {
        guard let ui, shownRequest != card?.id else { return }
        shownRequest = card?.id
        if let card {
            let folder = workspace.isEmpty ? NSHomeDirectory() : workspace
            dojo_pane_request(ui, card.id.uuidString, card.heading, "Starting folder  " + folder, card.preview)
        } else {
            dojo_pane_request(ui, nil, nil, nil, nil)
        }
    }

    private func activity(_ diffs: Int32) {
        reading?.cancel()
        reading = nil
        guard diffs >= 0, let ui else { return }
        guard let (bus, review, directory) = review?() else {
            dojo_pane_activity(ui, "", "Activity unavailable.", 0)
            return
        }
        let available: Int32 = review.hasSession ? 1 : 0
        dojo_pane_activity(ui, review.summary, "Reading activity…", available)
        reading = Task { [weak self] in
            let text = await bus.activityDetails(for: review, directory: directory, diff: diffs == 1)
            guard !Task.isCancelled, let ui = self?.ui else { return }
            dojo_pane_activity(ui, review.summary, text, available)
        }
    }

    func link(_ id: String, action: @escaping () -> Void) {
        onIssue = action
        if let ui { dojo_pane_link(ui, id) }
    }

    func focus() {
        if let ui { dojo_pane_focus(ui) }
    }

    /// The header and the tab. `words` and `note` are Pango markup.
    func setHeader(name: String, words: String, note: String, state: PaneState, stateWord: String, unseen: Bool, canReopen: Bool) {
        studioTransition(state)
        if let ui { dojo_pane_set_header(ui, name, words, note, state.rawValue, stateWord, unseen ? 1 : 0, canReopen ? 1 : 0) }
    }

    /// What the pane says it is working on, beside its name and on its tab; `idle` when it has been idle long.
    func setLabel(_ label: String, tab: String, idle: String, tip: String) {
        if let ui { dojo_pane_set_label(ui, label, tab, idle, tip) }
    }

    /// A Runner strip's line.
    func setStrip(phase: String, state: PaneState, status: String) {
        if let ui { dojo_pane_set_strip(ui, phase, state.rawValue, status) }
    }

    /// A Runner strip's log, open above its line or closed.
    func setLogOpen(_ open: Bool) {
        if let ui { dojo_pane_set_log_open(ui, open ? 1 : 0) }
    }

    /// The two panes swap places in the grid.
    static func swap(_ a: LinuxPane, _ b: LinuxPane) {
        if let first = a.ui, let second = b.ui { dojo_pane_swap(first, second) }
    }

    /// The pane's tab, which fills the window.
    func showAlone() {
        if let ui { dojo_pane_show_alone(ui) }
    }

    /// Whether the pane's tab is the one showing.
    var isAlone: Bool { ui.map { dojo_pane_is_alone($0) != 0 } ?? false }

    /// Whether the pane has the keys, in the window in front.
    var hasKeys: Bool { ui.map { dojo_pane_has_keys($0) != 0 } ?? false }

    /// Whether the pane holds focus or was the last focused pane in this window.
    var isFocused: Bool { ui.map { dojo_pane_is_focused($0) != 0 } ?? false }

    func setTextSize(_ points: Double) {
        if let ui { dojo_pane_set_font_size(ui, points) }
    }

    // MARK: the process

    func startProcess(executable: String, args: [String], environment: [String]?, currentDirectory: String?) {
        // The size the widget has by now: the program starts on a terminal of that size.
        if let ui {
            var columns: Int32 = 0, rows: Int32 = 0
            dojo_pane_get_size(ui, &columns, &rows)
            if columns > 0, rows > 0 { screen.resize(columns: Int(columns), rows: Int(rows)) }
        }
        process.startProcess(executable: executable, args: args, environment: environment, execName: nil,
                             currentDirectory: currentDirectory)
    }

    fileprivate func windowSize() -> winsize {
        let size = screen.size
        return winsize(ws_row: UInt16(size.rows), ws_col: UInt16(size.columns), ws_xpixel: 0, ws_ypixel: 0)
    }

    private var pendingLaunch: (() -> Void)?

    /// VTE reports its first allocation before the next owner keystroke in
    /// most windows. A hidden tab may never be allocated, so keep a fallback.
    func whenSized(_ launch: @escaping () -> Void) {
        pendingLaunch = launch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in self?.launchOnce() }
    }

    private func launchOnce() {
        let launch = pendingLaunch
        pendingLaunch = nil
        launch?()
    }

    private func resized(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        screen.resize(columns: columns, rows: rows)
        var size = windowSize()
        _ = process.updateWindowSize(&size)
        launchOnce()
    }

    /// The owner's keys, and the terminal's own answers to the program's queries.
    private func typed(_ bytes: [UInt8]) {
        onOwnerInput?(OwnerInput.key(bytes[...]))
        process.send(data: bytes[...])
    }

    fileprivate func ended(_ code: Int32?) {
        onExit?(code)
    }

    fileprivate func copied(_ text: String) {
        onClipboard?(text)
    }

    // MARK: PaneIO

    func write(_ bytes: [UInt8]) {
        process.send(data: bytes[...])
    }

    func screenText() -> String { screen.text() }
    /// The size the program's terminal has (the launch proof checks a hidden pane keeps it).
    var programSize: (columns: Int, rows: Int) { screen.size }

    func visibleText() -> String { screen.visibleText() }

    var bracketedPasteEnabled: Bool { screen.bracketedPaste }

    var columns: Int { screen.size.columns }

    func usedCells(last: Int) -> [Int]? { screen.usedCells(last: last) }

    func liveScreen() -> PaneScreen { screen.live() }

    // MARK: bytes from the harness

    /// Bytes from the harness that might be the start of a `[from: <name>]` tag, held for the next chunk.
    private var carry: [UInt8] = []
    /// A control sequence cut off at the end of a chunk, held for the next.
    private var sequenceCarry: [UInt8] = []
    private var flush: DispatchWorkItem?

    /// To both terminals.
    private func present(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        if let ui {
            bytes.withUnsafeBufferPointer { buffer in
                buffer.withMemoryRebound(to: CChar.self) { dojo_pane_feed(ui, $0.baseAddress, $0.count) }
            }
        }
        screen.feed(bytes)
    }

    /// A line of the app's own in the pane, as when a host cannot be reached.
    func feed(text: String) {
        present(Array(text.utf8))
    }

    /// On the way from the harness to the screen, a white background becomes the message band and every
    /// `[from: <name>]` tag is wrapped in the Xyntetik green, as on the Mac. The shade is a slot of the
    /// terminal's palette (Repaint.bandSlot), which the window sets for a lit pane and a dimmed one.
    fileprivate func show(_ bytes: [UInt8]) {
        flush?.cancel()
        let repainted = Repaint.apply(bytes, carry: &sequenceCarry)
        present(Highlight.tagged(repainted, carry: &carry, color: Highlight.tagColor))
        guard !carry.isEmpty || !sequenceCarry.isEmpty else { return }
        // A chunk ended inside a possible tag or sequence; if nothing follows at once, show the bytes as they are.
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Stream order: the tag carry holds the end of the repainted output, the sequence carry the
            // raw tail after it.
            let held = self.carry + self.sequenceCarry
            self.sequenceCarry = []
            self.carry = []
            self.present(held)
        }
        flush = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: item)
    }
}

/// SwiftTerm's terminal with no view, and the pane's end of its process. The delegates' methods are not
/// the main actor's by their protocols; the process delivers on the main queue, so they are in fact.
private final class Screen: TerminalDelegate, LocalProcessDelegate, @unchecked Sendable {
    weak var pane: LinuxPane?
    private var terminal: Terminal!

    init() {
        terminal = Terminal(delegate: self, options: TerminalOptions(cols: 80, rows: 24, scrollback: 10000))
    }

    var size: (columns: Int, rows: Int) { (terminal.cols, terminal.rows) }

    func feed(_ bytes: [UInt8]) {
        terminal.terminalLock.withLock { terminal.feed(buffer: bytes[...]) }
    }

    func resize(columns: Int, rows: Int) {
        guard columns != terminal.cols || rows != terminal.rows else { return }
        terminal.terminalLock.withLock { terminal.resize(cols: columns, rows: rows) }
    }

    func text() -> String {
        let data: Data = terminal.terminalLock.withLock { terminal.getBufferAsData() }
        return String(decoding: data, as: UTF8.self)
    }

    func visibleText() -> String {
        terminal.contentSnapshot(region: .history(maximumScrollbackRows: 0)).rows.map(\.text).joined(separator: "\n")
    }

    var bracketedPaste: Bool { terminal.inputStateSnapshot().bracketedPasteMode }

    /// As the Mac's pane counts them: up to each row's last character that is not a blank.
    func usedCells(last: Int) -> [Int]? {
        terminal.contentSnapshot(region: .history(maximumScrollbackRows: max(last, 0))).rows.map { row in
            row.cells.lastIndex { !$0.text.isEmpty && $0.text != "\u{0}" && $0.text != " " }.map { $0 + max(row.cells[$0].width, 1) } ?? 0
        }
    }

    /// The live screen in one step, as the Mac's pane gives it: a row the terminal wrapped is joined to the
    /// one it continues, with the blanks the copy trimmed off its end put back.
    func live() -> PaneScreen {
        let snapshot = terminal.contentSnapshot(region: .history(maximumScrollbackRows: 0))
        return PaneScreen(snapshot: snapshot)
    }

    // MARK: TerminalDelegate

    /// VTE answers the program; this terminal's answers go nowhere.
    func send(source: Terminal, data: ArraySlice<UInt8>) {}
    func showCursor(source: Terminal) {}
    func hideCursor(source: Terminal) {}

    /// A program's text for the clipboard (OSC 52): VTE has no such thing, so this terminal's word is taken.
    func clipboardCopy(source: Terminal, content: TerminalData) {
        let text = String(decoding: content, as: UTF8.self)
        guard !text.isEmpty else { return }
        MainActor.assumeIsolated { pane?.copied(text) }
    }

    // MARK: LocalProcessDelegate

    func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
        MainActor.assumeIsolated { pane?.ended(exitCode) }
    }

    func dataReceived(slice: ArraySlice<UInt8>) {
        let bytes = Array(slice)
        MainActor.assumeIsolated { pane?.show(bytes) }
    }

    func getWindowSize() -> winsize {
        winsize(ws_row: UInt16(terminal.rows), ws_col: UInt16(terminal.cols), ws_xpixel: 0, ws_ypixel: 0)
    }
}
