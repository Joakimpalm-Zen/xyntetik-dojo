import BockaCore
import Foundation
#if canImport(Security)
import Security
#endif

/// What the bus needs from a terminal pane.
@MainActor
public protocol PaneIO: AnyObject {
    /// Writes bytes into the pane's pty as if typed.
    func write(_ bytes: [UInt8])
    /// The screen and scrollback as text, one line per row.
    func screenText() -> String
    /// The rows on screen right now, without the scrollback; what `tick` watches for change.
    func visibleText() -> String
    /// Whether the program in the pane turned on bracketed paste.
    var bracketedPasteEnabled: Bool { get }
    /// The live screen as the terminal holds it, for the rule that looks for the harness's composer (D35.1):
    /// its lines, with rows the terminal wrapped joined again, and the line the cursor is on, taken in one
    /// step, and which of the terminal's two buffers is showing. A pane that cannot say gives its screen
    /// text row by row, no cursor and no buffer.
    func liveScreen() -> PaneScreen
    /// How many columns wide the pane is, 0 when that is not known. `read` uses it to find a key that ran
    /// past the right edge into the next row (D35.4).
    var columns: Int { get }
    /// For the last rows of `screenText()`, at least `last` of them that are not empty rows at its end: how
    /// many of the terminal's cells each uses, up to its last character that is not a blank. The terminal
    /// knows this and the text does not say it. Nil when the pane cannot tell. Within the pane's width only:
    /// a row the terminal kept past its right edge after a narrowing is in `screenText()` whole, and its
    /// count stops at the edge, so a row can have more characters than this says (`Redact.rowsThatReach`).
    func usedCells(last: Int) -> [Int]?
}

public struct PaneScreen: Equatable, Sendable {
    public var lines: [String]
    /// Which of `lines` the cursor is on; nil when the terminal does not say.
    public var cursorLine: Int?
    var dimHintAtCursor = false
    /// Whether the terminal shows its alternate buffer, the one a full-screen program switches to; nil when
    /// the terminal does not say.
    public var alternate: Bool?

    public init(lines: [String], cursorLine: Int? = nil, alternate: Bool? = nil) {
        self.lines = lines
        self.cursorLine = cursorLine
        self.alternate = alternate
    }
}

public extension PaneIO {
    func liveScreen() -> PaneScreen { PaneScreen(lines: screenText().components(separatedBy: "\n")) }
    var columns: Int { 0 }
    func usedCells(last: Int) -> [Int]? { nil }
}

/// The message bus: pane registry, per-pane state, queued messages and the operations (`handle` lists them).
/// Every request carries a pane's token; the token tells the bus who is asking.
@MainActor
public final class Bus {
    /// Where the relay's config is, nil for none: see `Relay`.
    public var relayConfig: URL?
    /// The record of bus traffic, nil for none: see `BusRecord`.
    public var record: BusRecord?
    private var relayRunning = false
    /// D15 (b): the outside route's token while the owner has it switched on (OutsideRoute); nil, no route.
    public var outsideToken: String?
    /// Who sends a line from outside Dojo: never in the list of panes, never a pane anyone can read.
    private lazy var outsider = Pane(name: Outside.sender, kind: .shell, host: "", token: "", model: "", state: .idle,
                                     unrestricted: false, io: nil)
    /// When the outside lines of the last minute were sent.
    private var outsideSent: [Date] = []

    /// Checklist progress reported by a Deshi pane via its `TaskProgress` hook (DH8.1.1).
    /// Tied to the originating pane and session; cleared on `total == 0`, session switch, or pane exit.
    public struct TaskProgress: Equatable, Sendable {
        public static let maxActiveLength = 120

        public let sessionId: String
        public let done: Int
        public let total: Int
        public let active: String?

        public init(sessionId: String, done: Int, total: Int, active: String? = nil) {
            let safeTotal = max(0, total)
            self.sessionId = sessionId
            self.done = min(max(0, done), safeTotal)
            self.total = safeTotal
            self.active = TaskProgress.sanitizeActive(active)
        }

        /// One-line active task label with control characters stripped, or nil when empty.
        public static func sanitizeActive(_ raw: String?) -> String? {
            guard let raw else { return nil }
            let clean = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return clean.count > maxActiveLength ? String(clean.prefix(maxActiveLength)) : clean
        }

        /// Compact display text for pane headers: `2/4 · Wire Bus.swift` or `2/4`.
        public func summary(maxActive: Int = 48) -> String {
            guard let active, !active.isEmpty, maxActive > 1 else { return "\(done)/\(total)" }
            let shown = active.count > maxActive ? String(active.prefix(maxActive - 1)) + "\u{2026}" : active
            return "\(done)/\(total) \u{00B7} \(shown)"
        }

        /// Public progress dictionary for `/panes`, `/state`, and `live.json` (never includes `session_id`).
        public var liveJSON: [String: Any] {
            var dict: [String: Any] = ["done": done, "total": total]
            if let active { dict["active"] = active }
            return dict
        }
    }

    public struct WorkerStop: Equatable, Sendable {
        public let reason: String
        public let count: Int
        public let limit: Int
    }

    public struct Info: Equatable, Sendable {
        public let name: String
        public let kind: HarnessKind
        public let host: String
        public let state: PaneState
        public let queued: Int
        public let model: String
        /// The owner has unsent text in the pane; the bus holds its queue until that is sent or cleared.
        public let draft: Bool
        /// The pane's screen shows no composer (a dialog is open there, or a screen the bus does not know):
        /// the bus holds its queue, or the Enter it owes, until one is back (D35.1).
        public let noComposer: Bool
        public let enterHold: String?
        public let usage: UsageBudget?

        public var deliveryNote: String? {
            if queued > 0 {
                if draft { return "\(queued) queued, unsent text here" }
                if needsOwnerEnter { return "\(queued) queued, Enter needed (typed before paste, head hidden)" }
                if let enterHold { return "\(queued) queued, \(enterHold)" }
                return noComposer ? "\(queued) queued, no composer on screen" : "\(queued) queued"
            }
            if needsOwnerEnter { return "Enter needed: typed before paste, composer head hidden" }
            if let enterHold { return "Enter held, \(enterHold)" }
            return noComposer ? "Enter held, message not in a free composer" : nil
        }

        /// The owner typed text without a subsequent proof the composer emptied, and the composer's head is
        /// hidden above the viewport: the bus left the paste in the composer and awaits the owner's Enter.
        public let needsOwnerEnter: Bool
        /// `coordinator` or `worker` once the owner has marked a coordinator (D21.2); empty before, and for
        /// panes that are not agents.
        public let role: String
        /// The panes a worker may read, by the owner's grant.
        public let reads: [String]
        /// Open claims for the pane's current name, followed by its optional note.
        public let label: String
        /// D15: when the pane's state last changed.
        public let since: Date
        /// D15: how long a labelled pane has been idle, once that is `idleFlagAfter` or more; nil otherwise.
        public let idleFlag: TimeInterval?
        /// DH8.1.1: active Deshi checklist progress tied to this pane's current session, or nil when empty.
        public let progress: TaskProgress?
        public let stop: WorkerStop?
        /// Private window data. Deliberately absent from json and live.json.
        public fileprivate(set) var activity: DeshiActivity?
        public let deshiSession: String?

        public init(name: String, kind: HarnessKind, host: String, state: PaneState, queued: Int, model: String,
                    draft: Bool, noComposer: Bool, needsOwnerEnter: Bool, role: String, reads: [String],
                    label: String, since: Date, idleFlag: TimeInterval?, progress: TaskProgress? = nil, stop: WorkerStop? = nil, deshiSession: String? = nil, enterHold: String? = nil, usage: UsageBudget? = nil) {
            self.name = name
            self.kind = kind
            self.host = host
            self.state = state
            self.queued = queued
            self.model = model
            self.draft = draft
            self.noComposer = noComposer
            self.needsOwnerEnter = needsOwnerEnter
            self.role = role
            self.reads = reads
            self.label = label
            self.since = since
            self.idleFlag = idleFlag
            self.progress = progress
            self.stop = stop
            self.deshiSession = deshiSession
            self.enterHold = enterHold
            self.usage = usage
        }

        var json: [String: Any] {
            var out: [String: Any] = [
                "name": name, "kind": kind.rawValue, "host": host, "state": state.rawValue, "queued": queued, "model": model,
                "draft": draft, "no_composer": noComposer, "needs_owner_enter": needsOwnerEnter,
                "role": role, "reads": reads, "label": label
            ]
            if let usage { out["usage"] = usage.json }
            if let enterHold { out["enter_hold"] = enterHold }
            if let deshiSession { out["session_id"] = deshiSession }
            if let stop {
                out["reason"] = stop.reason
                out["count"] = stop.count
                out["limit"] = stop.limit
            }
            if let progress { out["progress"] = progress.liveJSON }
            return out
        }
    }

    /// Follow the individual message through a flush. Older entries may
    /// leave in a separate batch while this one is still waiting.
    struct QueuedMessage {
        let id = UUID().uuidString.lowercased()
        let sender: Pane
        let text: String
        let newTask: Bool
        var notice = false
        var compact = false
    }

    final class Pane {
        var name: String
        let kind: HarnessKind
        let host: String
        var token: String
        var model: String
        var state: PaneState
        /// D15: when `state` last changed, by the bus's clock.
        var stateSince = Date()
        /// D15: set by the pane itself, one line.
        var label = ""
        var usage: UsageBudget?
        var usageHold = UsageHold()
        weak var warnedCoordinator: Pane?
        /// DH8.1.1: active Deshi checklist progress, bound session ID, and monotonic hook sequence.
        // Only a ticket minted for this pane can switch its session. Text
        // typed or quoted in a terminal cannot manufacture a new assignment.
        var tasks: [String: String] = [:]
        var assignment: UUID?
        var activity: DeshiActivity?
        var decisions: ApprovalSocket?
        var answered: (request: UUID, run: UUID, choice: DeshiApproval.Choice)?
        var stop: WorkerStop?
        var taskProgress: TaskProgress?
        var progressSessionId: String?
        var progressSeq: Int64?
        /// The idle flag's minutes as the header last showed them, so the header redraws once a minute.
        var flaggedMinutes: Int?
        /// The harness skips its own permission prompts (D21.1, ticked); the record says so beside each delivery.
        let unrestricted: Bool
        /// When the pane last reached a permission prompt.
        var promptSince: Date?
        /// The owner marked this pane as the coordinator (D21.2); at most one pane is.
        var coordinator = false
        /// The panes this one may read while it is a worker, by the owner's grant.
        var mayRead: [ObjectIdentifier] = []
        /// Who sent what; the `[from: name]` line is built at delivery, so a renamed sender is named right.
        var queue: [QueuedMessage] = []
        // A pasted prefix still belongs to the queue until Enter or a recorded drop.
        // Receipts and the header count the suffix still waiting to reach the input.
        var pastedCount = 0
        var waiting: ArraySlice<QueuedMessage> { queue.dropFirst(pastedCount) }
        var lastOwnerInput: Date?
        /// When the owner last typed a key that can add text, apart from the other keys (D26).
        var lastOwnerText: Date?
        /// The message text is in the composer and its Enter is still to come.
        var studioPending = false
        var studioCancelled = false
        var enterPending = false
        /// D26: the bus's text is in the composer and the guard held its Enter back; it is pressed once the guard
        /// clears, unless the owner types text first, which leaves the composer to them.
        var enterOwed = false
        /// When the owed text went into the composer.
        var pastedAt: Date?
        /// When the bus last pressed Enter in this pane (the second read of #116).
        var enterSentAt: Date?
        /// The owner may have unsent text in the composer: set by any key that can add text, cleared by
        /// Ctrl-C or by the harness reporting a submission that nothing was typed after.
        var hasDraft = false
        /// Text keys came after the last Enter: a submission hook arriving now is for an earlier prompt.
        var typedSinceSubmit = false
        /// The owner typed text in this pane since the last proof the composer was emptied (a submit hook
        /// for the owner's own prompt, a shell/runner Enter, Ctrl-C, or an Enter over a fully visible paste).
        /// Unlike `hasDraft`, screen redraws never clear this fact.
        var ownerTypedUnproven = false
        /// The owner pressed Enter since their last unproven text key (`ownerTypedUnproven`).
        var ownerSubmitted = false
        /// Pastes the bus submitted by Enter and has not yet matched to a `UserPromptSubmit` hook.
        var busPastes: [String] = []
        /// An Enter is held because `ownerTypedUnproven` is true while the composer's head is hidden above.
        var needsOwnerEnter = false
        /// The bus looked for the harness's composer on the screen and did not see one, so it typed nothing,
        /// or held back an Enter (D35.1). True only while something waits on it: a queue, or an Enter.
        var noComposer = false
        var enterHold: String?
        /// What the bus last pasted into the composer and has not yet pressed Enter on: the Enter goes out
        /// only once the composer shows this, so the bus's own text is never taken for a dialog, and an Enter
        /// never goes to a screen the text did not reach.
        var pasted: String?
        /// The composer as the bus saw it when it typed `pasted`: its Enter is pressed against this, so a
        /// stand-in that was there already, or a dialog that opened under the composer, is not taken for the
        /// paste having arrived in a composer that is free.
        var look: Composer.Look?
        /// The owner emptied the composer while the bus's Enter was still to come: the text is no longer
        /// there for the bus to send.
        var enterCancelled = false
        /// The owner pressed Enter after the bus's paste and before the bus's own Enter. That sent the text
        /// only if there is evidence of it (`ownersEnter`): in a harness Enter can also accept a completion,
        /// or answer a dialog, and leave the text where it is.
        var ownerEnterAfterPaste = false
        /// A hook reported a prompt submitted from the composer, and the prompt it carried was `pasted`.
        var hookCarriedThePaste = false
        /// While an Enter is owed: the rows under the composer as last seen, each as its parts, and since
        /// when they have read like that (`footerSettled`).
        var settling: (rows: [[String]], since: Date)?
        /// Which of the terminal's two buffers the harness draws itself in, as seen when a hook last said the
        /// harness was at its composer (a turn ended, or a prompt was sent from it). A pager or an editor the
        /// owner opened shows in the other one, and can show a file that reads as a composer; the bus types
        /// nothing there. Nil until such a hook has come, and the bus then goes by the screen alone.
        var harnessBuffer: Bool?
        /// The screen as last seen by `tick`, and since when it has looked like that.
        var screenHash = 0
        var quietSince: Date?
        /// A hook reported this turn running, and none has reported its end. The still-screen rule may have
        /// called the pane idle in the meantime; that leaves the turn open, so a late Stop still counts.
        var turnOpen = false
        /// The old harness is leaving. Hold the queue until its replacement takes over.
        var switchingRunner = false
        /// The harness's session, to resume it. Never in what the bus tells other panes.
        var sessionId: String?
        /// Panes that asked to hear when this one next stops, and since when.
        var watchers: [(asker: Pane, since: Date)] = []
        weak var io: PaneIO?

        init(name: String, kind: HarnessKind, host: String, token: String, model: String, state: PaneState, unrestricted: Bool,
             io: PaneIO?) {
            self.name = name
            self.kind = kind
            self.host = host
            self.token = token
            self.model = model
            self.state = state
            self.unrestricted = unrestricted
            self.io = io
        }

        /// What the record calls the pane's permission setting; nil where there are no prompts to keep.
        var posture: String? {
            switch kind {
            case .shell, .runner: return nil
            default: return unrestricted ? "unrestricted" : "prompts"
            }
        }
    }

    /// How long a request to hear about a pane lasts.
    public static let watchHours = 12
    public static let maxMessageLength = 16_000
    public static let maxReadLines = 500
    /// D15: a label is short: an item ID or two, a word or three.
    public static let maxLabelLength = 40
    /// D15: a pane idle this long while it has a label is flagged in its header and tab.
    public var idleFlagAfter: TimeInterval = 600

    private var panes: [Pane] = []
    /// Called after any change a pane header shows.
    public var onChange: (() -> Void)?
    public var onStudioTurnEnded: ((String) -> Void)?
    public var onStudioEntry: ((String, StudioEntry) -> Void)?
    /// A pane's session id changed.
    public var onSession: (() -> Void)?
    /// A pane reported, through a hook, something the owner may want to know. See `Attention`.
    public var onAttention: ((String, Attention) -> Void)?
    /// The harnesses whose cursor is known to sit on the composer while it takes input. For those the cursor's
    /// line is part of the evidence the bus wants before it types (D35.1). Empty until a real pane of each
    /// harness has been looked at, by hand, at a restart of the app: a harness that draws its own cursor and
    /// parks the terminal's elsewhere would otherwise never be typed into.
    public var cursorEvidence: Set<HarnessKind> = []
    /// Delay between typing a message and pressing Enter, so the harness sees the paste end first.
    public var submitDelay: TimeInterval = 0.15
    /// The bus does not type into a pane the owner typed into this recently.
    public var ownerQuietInterval: TimeInterval = 3
    /// How long after its own Enter the bus waits before it types the next message: the harness takes the
    /// Enter, and the screen shows what it did, a moment later (the second read of #116).
    public var enterSettleInterval: TimeInterval = 0.5
    /// A `running` pane whose screen has not changed for this long is idle again: its turn ended without
    /// a Stop hook (an API error, a lost hook). Every harness animates a spinner while it works.
    public var idleAfterQuiet: TimeInterval = 15
    /// A `starting` pane of a harness with an idle fingerprint is idle once its screen shows the fingerprint
    /// and has not changed for this long.
    public var readyAfterQuiet: TimeInterval = 3
    public var now: () -> Date = { Date() }
    /// Runs `work` after `delay` on the main queue; a test swaps it to fire by hand.
    public var schedule: (TimeInterval, @escaping () -> Void) -> Void = { delay, work in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    public init() {}

    /// agy's settings on this machine, which the send-now key reads and never writes (D80).
    public var agySettings = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".gemini/antigravity-cli/settings.json")

    // MARK: registry

    public var names: [String] { panes.map(\.name) }
    public var all: [Info] { panes.map(info) }

    /// Asynchronous launch work follows the terminal across renames. A replacement
    /// with the same name must never take the previous terminal's reply.
    func name(of io: PaneIO) -> String? { panes.first { $0.io === io }?.name }
    func terminal(_ name: String) -> PaneIO? { pane(named: name)?.io }

    public func info(_ name: String) -> Info? { pane(named: name).map(info) }

    /// Registers a pane and returns its token. Harness panes start as `starting` and change state from hooks.
    /// `unrestricted` is the pane's D21.1 setting, for the record.
    @discardableResult
    public func add(name: String, kind: HarnessKind, host: String = "", model: String = "", unrestricted: Bool = false,
                    assignment: UUID? = nil, io: PaneIO? = nil) -> String {
        precondition(pane(named: name) == nil, "duplicate pane name \(name)")
        let token = Bus.newToken()
        let initial: PaneState = kind == .shell ? .idle : .starting
        let p = Pane(name: name, kind: kind, host: host, token: token, model: model, state: initial, unrestricted: unrestricted,
                     io: io)
        if kind == .deshi && host.isEmpty { p.assignment = assignment }
        p.stateSince = now()
        panes.append(p)
        claimsMayHaveChanged(p)
        note(["op": "open", "pane": name, "kind": kind.rawValue, "host": host, "posture": p.posture as Any])
        onChange?()
        return token
    }

    public func attach(_ io: PaneIO, to name: String) {
        pane(named: name)?.io = io
    }

    /// Gives a pane a new name. Its token, state and queue stay; from now on its messages carry the new name
    /// and others reach it by the new name only. Returns a reason when the name is not usable.
    public func rename(_ name: String, to new: String) -> String? {
        guard let p = pane(named: name) else { return "no pane named '\(name)'" }
        guard PaneNames.isValid(new) else { return PaneNames.rule }
        if new == name { return nil }
        // BOCKA_ACTOR in a running worker cannot be renamed. Giving the old name
        // to another pane would also send that pane the worker's change notices.
        guard p.assignment == nil else {
            return "This pane keeps its name for Bocka claims and change notices."
        }
        guard pane(named: new) == nil else { return "\(new) is already open." }
        p.name = new
        claimsMayHaveChanged(p)
        note(["op": "rename", "pane": name, "to": new])
        onChange?()
        return nil
    }

    public func remove(_ name: String) {
        let gone = pane(named: name)
        if let gone {
            gone.decisions?.stop()
            gone.state = .exited
            endQueue(gone, why: "pane closed")
            note(["op": "close", "pane": name])
        }
        // a queue elsewhere can still hold it as a sender: it is no pane to type into any more
        panes.removeAll { $0.name == name }
        if let gone { claimsMayHaveChanged(gone) }
        for p in panes { p.watchers.removeAll { $0.asker === gone } }
        if let gone { for p in panes { p.mayRead.removeAll { $0 == ObjectIdentifier(gone) } } }
        if let gone { tellWatchers(of: gone, "\(gone.name) was closed.") }
        onChange?()
    }

    public func setState(_ name: String, _ state: PaneState) {
        guard let p = pane(named: name), p.state != state else { return }
        var line: [String: Any] = ["op": "pane-state", "pane": name, "state": state.rawValue, "was": p.state.rawValue]
        if p.state == .prompt {
            // Who answered it: the owner's keys came in between, or nothing did. The bus never types into a
            // prompt, so no delivery can have.
            line["owner_keys"] = p.lastOwnerInput.map { $0 >= (p.promptSince ?? .distantPast) } ?? false
        }
        if p.state == .prompt {
            p.decisions?.withdraw()
            p.answered = nil
        }
        if p.studioPending { p.studioCancelled = true }
        if state == .prompt { p.promptSince = now() }
        if state == .exited {
            p.decisions?.stop()
            p.state = .exited
            p.activity = nil
            p.usage = nil
            endQueue(p, why: "pane exited")
            p.tasks.removeAll()
            p.taskProgress = nil
            p.progressSessionId = nil
            p.progressSeq = nil
        }
        note(line)
        p.state = state
        cancelStaleCompact(p)
        p.stateSince = now()
        onChange?()
        flush(p)
        switch state {
        // A hook's end of a turn has told them already. What is left is the still-screen rule, and the line
        // says so while a hook-reported turn is open: the bus does not know that turn ended.
        case .idle:
            tellWatchers(of: p, p.turnOpen ? "\(p.name) looks idle: its screen has been still for \(Int(idleAfterQuiet)) seconds, "
                + "but no hook has reported the end of its turn." : "\(p.name) is idle.")
        case .prompt: tellWatchers(of: p, "\(p.name) is at a prompt.")
        case .exited: tellWatchers(of: p, "\(p.name) has exited.")
        case .starting, .running: break
        }
    }

    /// Ends every request to hear about `target`, with one line to each asker. The line is queued like any
    /// message, so the usual holds apply. It carries the target's tag and says it comes from the bus, because
    /// the target did not write it.
    private func tellWatchers(of target: Pane, _ news: String) {
        let watchers = target.watchers
        target.watchers = []
        for watcher in watchers { tell(watcher.asker, about: target, news) }
    }

    private func tell(_ asker: Pane, about target: Pane, _ news: String) {
        guard asker.state != .exited, panes.contains(where: { $0 === asker }) else { return }
        asker.queue.append(QueuedMessage(sender: target, text: "Bus notice: " + news, newTask: false, notice: true))
        if asker !== target { flush(asker) }
    }

    /// The session this pane can resume, nil before its first turn.
    public func sessionId(_ name: String) -> String? { pane(named: name)?.sessionId }

    /// For a pane whose session the app chose or already knows.
    public func setSession(_ name: String, _ id: String?) {
        guard let p = pane(named: name) else { return }
        if p.sessionId != id {
            p.decisions?.withdraw()
            p.answered = nil
            p.tasks.removeAll()
            p.activity = nil
        }
        p.sessionId = id
        if p.progressSessionId != id {
            p.progressSessionId = id
            p.progressSeq = nil
            if p.taskProgress != nil && p.taskProgress?.sessionId != id {
                p.taskProgress = nil
                onChange?()
            }
        }
    }

    /// Claim the gap between turns synchronously, before asking the old process
    /// to exit. The terminal, session, grants and queued messages belong to the pane.
    public func beginRunnerChange(_ name: String, session: String) -> Bool {
        guard let p = pane(named: name), p.host.isEmpty, p.kind.usesRunner, p.sessionId == session, !session.isEmpty,
              !p.switchingRunner, !p.studioPending, p.state == .idle, !p.turnOpen, !p.hasDraft, !p.enterPending, !p.enterOwed, p.pastedCount == 0,
              p.queue.isEmpty || runnerHold?(p.name) != nil,
              let io = p.io, readyForPaste(p, io),
              p.kind == .pi || Composer.shownEmpty(kind: p.kind, screen: io.liveScreen(), columns: io.columns) else { return false }
        p.decisions?.stop()
        p.switchingRunner = true
        setState(name, .starting)
        return true
    }

    /// Called after the old program exits. Only the replacement can report the new sequence.
    @discardableResult
    public func finishRunnerChange(_ name: String) -> String? {
        guard let p = pane(named: name), p.switchingRunner else { return nil }
        if p.kind == .deshi {
            p.token = Bus.newToken()
            p.progressSeq = nil
            p.activity = nil
        }
        p.switchingRunner = false
        p.quietSince = nil
        p.harnessBuffer = nil
        p.usage = nil
        p.usageHold = UsageHold()
        p.stateSince = now()
        onChange?()
        return p.token
    }

    /// A quiet screen between tools is not proof of a completed turn.
    public func hasOpenTurn(_ name: String) -> Bool {
        guard let pane = pane(named: name) else { return false }
        return pane.turnOpen || pane.state == .running || pane.state == .prompt
    }

    public func setModel(_ name: String, _ model: String) {
        guard let p = pane(named: name), p.model != model else { return }
        p.model = model
        onChange?()
    }

    /// What an owner keystroke did to the pane's composer.
    public enum OwnerKey: Equatable {
        /// May have put text in the composer: a character, a paste, an editing chord.
        case text
        /// History recall (Up/Down): harness draws recalled prompt immediately without echo delay.
        case history
        /// Enter: a submission in a shell; in a harness only its UserPromptSubmit hook proves one.
        case submit
        /// Emptied the composer (Ctrl-C): known empty.
        case clear
        /// Moved or deleted: whatever was there may still be there.
        case other
        /// Not the owner at all: the terminal answering the program's query.
        case reply
        /// The pointer moved or the wheel turned over a pane whose program tracks the mouse (Claude Code since
        /// 2.1.322). No text, and not the owner typing: it neither holds a delivery nor stops its Enter (D26).
        case pointer
    }

    private func keyReachesComposer(_ p: Pane) -> Bool {
        if p.state == .prompt { return false }
        if let home = p.harnessBuffer, let alt = p.io?.liveScreen().alternate, alt != home { return false }
        return true
    }

    private func recordBusPaste(_ p: Pane, _ text: String?) {
        guard let text, !text.isEmpty else { return }
        p.busPastes.append(text)
        if p.busPastes.count > 32 { p.busPastes.removeFirst(p.busPastes.count - 32) }
    }

    /// The owner's send-now key (D80): what is typed in the pane goes to its harness right away, on the key
    /// that harness has for it. False when nothing was typed: at a permission prompt, where an Enter could
    /// approve, in a pane that has ended, and in the model server.
    @discardableResult
    public func sendNow(_ name: String) -> Bool {
        guard let p = pane(named: name), !p.switchingRunner, let io = p.io, p.state != .prompt, p.state != .exited else { return false }
        let agyNow = p.kind == .agy && p.host.isEmpty && SendNow.agySendsImmediately(agySettings)
        guard let keys = SendNow.keys(for: p.kind, busy: p.state == .running, agySendsImmediately: agyNow) else { return false }
        noteOwnerInput(name, .submit)
        io.write(keys)
        return true
    }

    /// The owner typed into the pane: hold relayed messages for a moment, and while text may be unsent.
    public func noteOwnerInput(_ name: String, _ key: OwnerKey = .text) {
        guard let p = pane(named: name), key != .reply, key != .pointer else { return }
        if p.studioPending { p.studioCancelled = true }
        p.lastOwnerInput = now()
        if key == .text || key == .history { p.lastOwnerText = now() }
        // The owner emptied the composer themselves: the bus's owed Enter would only send an empty line.
        if p.enterOwed, key == .clear {
            p.enterOwed = false
            finishPaste(p, .dropped("the owner emptied the composer"))
            note(["op": "enter", "pane": name, "outcome": "dropped", "why": "the owner emptied the composer"])
        }
        // The same while the bus's Enter is still on its way: when its moment comes there is nothing to press
        // it on, and an Enter owed for text that is gone would hold every later message.
        if p.enterPending, key == .clear { p.enterCancelled = true }
        // The owner's Enter over the bus's text is another matter: it sent the text only if something shows
        // that it did. Until then the bus's Enter stays owed.
        if p.enterOwed || p.enterPending, key == .submit { p.ownerEnterAfterPaste = true }
        // Each submission the owner makes from the keyboard, with no content.
        if key == .submit { note(["op": "owner-submit", "pane": name]) }
        let before = p.hasDraft
        switch key {
        case .text:
            if keyReachesComposer(p) {
                p.hasDraft = true
                p.typedSinceSubmit = true
                p.ownerTypedUnproven = true
                p.ownerSubmitted = false
            }
        case .history:
            if keyReachesComposer(p) {
                p.hasDraft = true
                p.typedSinceSubmit = true
            }
        case .clear:
            p.hasDraft = false
            p.typedSinceSubmit = false
            p.ownerTypedUnproven = false
            p.ownerSubmitted = false
        case .submit:
            p.typedSinceSubmit = false
            if p.ownerTypedUnproven { p.ownerSubmitted = true }
            if p.kind == .shell || p.kind == .runner {
                p.hasDraft = false
                p.ownerTypedUnproven = false
                p.ownerSubmitted = false
            }   // no hooks there: Enter is it
        case .other, .reply, .pointer: break
        }
        if before != p.hasDraft { onChange?() }
    }

    /// A read may come between ticks. Sample on send and on a state query as
    /// well, without waiting for a hook or a quiet screen.
    private func readUsage(_ p: Pane) {
        guard p.state != .exited, [.claude, .codex, .agy].contains(p.kind), let io = p.io else { return }
        let screen = io.liveScreen()
        if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return }
        guard let look = Composer.look(kind: p.kind, lines: screen.lines, cursorLine: nil,
                                       alternate: screen.alternate, columns: io.columns) else { return }
        updateUsage(p, screen, look)
    }

    private func updateUsage(_ p: Pane, _ screen: PaneScreen, _ look: Composer.Look) {
        let usage = UsageBudget.read(kind: p.kind, lines: screen.lines, footer: look.under)
        guard usage != p.usage else { return }
        p.usage = usage
        if let usage { p.usageHold.update(usage, now: now()) }
        if usage?.low == false { p.warnedCoordinator = nil }
        onChange?()
    }

    private func heldForUsage(_ p: Pane) -> Bool {
        p.usage?.exhausted == true && p.usageHold.active(at: now())
    }

    private func warnIfLow(_ p: Pane) {
        guard let usage = p.usage, usage.low, let coordinator = panes.first(where: { $0.coordinator }),
              coordinator !== p, coordinator !== p.warnedCoordinator, coordinator.state != .exited else { return }
        p.warnedCoordinator = coordinator
        tell(coordinator, about: p, "\(p.name) is low on usage. \(usage.summary).")
    }

    private var claims = ClaimLabels.Snapshot()
    private var readingClaims = false
    private var nextClaimRead: Date?

    /// Normal windows only. Tests and smoke builds never read the owner's plan.
    public func followClaims() {
        nextClaimRead = .distantPast
    }

    func setClaims(_ snapshot: ClaimLabels.Snapshot?) {
        let updated = snapshot ?? [:]
        guard claims != updated else { return }
        claims = updated
        onChange?()
    }

    private func claimsMayHaveChanged(_ p: Pane) {
        guard nextClaimRead != nil, p.host.isEmpty, p.kind.isAgent else { return }
        nextClaimRead = .distantPast
        if !panes.contains(where: { $0.host.isEmpty && $0.kind.isAgent }) { setClaims(nil) }
    }

    private func refreshClaims() {
        guard let due = nextClaimRead, now() >= due, !readingClaims,
              panes.contains(where: { $0.host.isEmpty && $0.kind.isAgent }) else { return }
        readingClaims = true
        // Events in this window coalesce until the next tick. A plan edit
        // made elsewhere may send no signal to any pane in this window.
        nextClaimRead = now().addingTimeInterval(5 * 60)
        readClaims { [weak self] list in
            guard let self else { return }
            self.readingClaims = false
            // A relabel arrived during the read. The next tick will
            // request a newer snapshot instead of restoring old IDs.
            if self.nextClaimRead != .distantPast { self.setClaims(list) }
        }
    }

    var readClaims: (@escaping @MainActor @Sendable (ClaimLabels.Snapshot?) -> Void) -> Void = { completion in
        DispatchQueue.global(qos: .utility).async {
            let list = ClaimLabels.read()
            DispatchQueue.main.async { completion(list) }
        }
    }

    private func displayedLabel(_ p: Pane) -> String {
        guard p.host.isEmpty, let ids = claims[p.name], !ids.isEmpty else { return p.label }
        return ids.joined(separator: ", ") + (p.label.isEmpty ? "" : " · " + p.label)
    }

    /// Delivers what can be delivered now and notices turns that ended without a Stop hook.
    /// The app calls this once a second.
    public func tick() {
        noteUnknownCallersLeftOut()
        refreshClaims()
        for p in panes {
            if !p.switchingRunner && (p.state == .running || p.state == .starting) { watchQuiet(p) }
            if p.queue.isEmpty { readUsage(p) }
            flush(p)
            warnIfLow(p)
            expireWatchers(of: p)
            // D15: the header says how long a labelled pane has been idle, a minute at a time.
            let minutes = idleFlag(of: p).map { Int($0 / 60) }
            if minutes != p.flaggedMinutes {
                p.flaggedMinutes = minutes
                onChange?()
            }
        }
    }

    private func idleFlag(of p: Pane) -> TimeInterval? {
        guard p.state == .idle, !displayedLabel(p).isEmpty else { return nil }
        let idle = now().timeIntervalSince(p.stateSince)
        return idle >= idleFlagAfter ? idle : nil
    }

    /// D15: the pane's own label, as the pane set it. One line, control characters taken out, at most
    /// `maxLabelLength` characters; empty clears it.
    private func label(_ sender: Pane, _ args: [String: Any], _ line: inout [String: Any]) -> (status: Int, body: Data) {
        guard let given = args["text"] as? String else { return error(400, "text is missing") }
        let clean = String(String.UnicodeScalarView(given.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        guard clean.count <= Bus.maxLabelLength else { return error(413, "a label is at most \(Bus.maxLabelLength) characters") }
        let note = sender.host.isEmpty ? ClaimLabels.note(clean) : clean
        if args["source"] as? String == "bocka" || note == nil {
            claimsMayHaveChanged(sender)
            line["source"] = "bocka"
        } else if let note, note != sender.label {
            sender.label = note
            sender.flaggedMinutes = nil
            onChange?()
        }
        let label = displayedLabel(sender)
        line["label"] = label
        return ok(["pane": sender.name, "label": label])
    }

    private func expireWatchers(of target: Pane) {
        let limit = TimeInterval(Bus.watchHours * 3600)
        let expired = target.watchers.filter { now().timeIntervalSince($0.since) >= limit }
        guard !expired.isEmpty else { return }
        target.watchers.removeAll { watcher in expired.contains { $0.asker === watcher.asker } }
        for watcher in expired {
            tell(watcher.asker, about: target, "nothing from \(target.name) in \(Bus.watchHours) hours; the request is dropped.")
        }
    }

    private func watchQuiet(_ p: Pane) {
        guard let io = p.io else { return }
        let screen = io.visibleText()
        if p.kind == .runner, p.state == .starting, p.model.isEmpty, let fetching = Bus.servingLine(screen) {
            setModel(p.name, "fetching \(fetching)")
        }
        let hash = screen.hashValue
        if hash != p.screenHash || p.quietSince == nil {
            p.screenHash = hash
            p.quietSince = now()
            return
        }
        let quiet = now().timeIntervalSince(p.quietSince!)
        switch p.state {
        case .running where quiet >= idleAfterQuiet && p.kind != .runner:
            setState(p.name, .idle)
        case .starting where quiet >= readyAfterQuiet:
            if let fingerprint = IdleFingerprint.text(for: p.kind), screen.contains(fingerprint) {
                // A server that listens is running for good; a harness showing its composer is idle.
                setState(p.name, p.kind == .runner ? .running : .idle)
            }
        default:
            break
        }
    }

    // MARK: roles (D21.2)

    public enum Role: String, Sendable { case coordinator, worker }

    /// The pane the owner marked as the coordinator, if any.
    public var coordinatorName: String? { panes.first { $0.coordinator }?.name }

    private func role(of p: Pane) -> Role? {
        guard p.kind.isAgent, panes.contains(where: { $0.coordinator }) else { return nil }
        return p.coordinator ? .coordinator : .worker
    }

    /// Marks `name` as the coordinator, or none with nil. One pane at most: marking one unmarks the other.
    /// Until a coordinator is marked every pane may do everything, as before roles (the owner's choice).
    /// Returns a reason when the pane cannot be one.
    @discardableResult
    public func setCoordinator(_ name: String?) -> String? {
        if let name {
            guard let p = pane(named: name) else { return "no pane named '\(name)'" }
            guard p.kind.isAgent else { return "\(name) is not an agent pane; only an agent can coordinate" }
            for other in panes { other.coordinator = other === p }
        } else {
            for other in panes { other.coordinator = false }
        }
        for p in panes { cancelStaleCompact(p) }
        note(["op": "role", "coordinator": name ?? ""])
        onChange?()
        return nil
    }

    /// Lets the worker `name` read `target`, or no longer.
    @discardableResult
    public func setRead(_ name: String, of target: String, allowed: Bool) -> String? {
        guard let p = pane(named: name) else { return "no pane named '\(name)'" }
        guard let t = pane(named: target), t !== p else { return "no other pane named '\(target)'" }
        p.mayRead.removeAll { $0 == ObjectIdentifier(t) }
        if allowed { p.mayRead.append(ObjectIdentifier(t)) }
        note(["op": "grant", "pane": name, "read": target, "allowed": allowed])
        onChange?()
        return nil
    }

    /// Why a worker may not do this, or nil. Only `read` and `watch` are limited: every pane may list the
    /// panes, ask a state and send (workers to each other too, the owner's choice); a pane that is not an
    /// agent, and every pane while no coordinator is marked, may do everything.
    private func refusal(_ op: String, from sender: Pane, _ args: [String: Any]) -> String? {
        guard role(of: sender) == .worker, let coordinator = panes.first(where: { $0.coordinator }),
              let target = target(args) else { return nil }
        switch op {
        case "read" where target !== sender && !sender.mayRead.contains(ObjectIdentifier(target)):
            return "read of '\(target.name)' is not allowed for '\(sender.name)', a worker pane; "
                + "ask the coordinator, '\(coordinator.name)'"
        case "watch" where target !== coordinator:
            return "watch of '\(target.name)' is not allowed for '\(sender.name)', a worker pane; "
                + "a worker watches only the coordinator, '\(coordinator.name)'"
        default:
            return nil
        }
    }

    // MARK: the configured relay

    /// Answers /relay when a relay is configured, later and off the main actor, since the program may take
    /// seconds and everything here runs on it. False leaves the request to `handle`, so with no config the
    /// route is what it always was: an unknown operation.
    public func relay(path: String, token: String?, body: Data, reply: @escaping @MainActor (Int, Data) -> Void) -> Bool {
        guard path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "relay", let config = relayConfig,
              let program = Relay.program(config: config) else { return false }
        var line: [String: Any] = ["op": "relay"]
        func refuse(_ result: (status: Int, body: Data)) -> Bool {
            let result = recorded(line, result)
            reply(result.status, result.body)
            return true
        }
        guard let token, let sender = panes.first(where: { $0.token == token }) else {
            let result = unknownCaller(line, error(401, "unknown or missing X-Dojo-Token"))
            reply(result.status, result.body)
            return true
        }
        line["from"] = sender.name
        guard case .success(let path) = program else {
            guard case .failure(let why) = program else { return true }
            return refuse(error(403, why))
        }
        let args = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        switch Relay.words(args?["args"]) {
        case .failure(let why):
            return refuse(error(400, why))
        case .success(let words):
            // Metadata only: the words are the owner's program's arguments, not a message to a pane.
            line["words"] = words.count
            guard !relayRunning else { return refuse(error(429, "a relay is already running; try again")) }
            relayRunning = true
            Relay.run(program: path, words: words, pane: sender.name) { [line] outcome in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.relayRunning = false
                    var line = line
                    line["code"] = Int(outcome.code)
                    if outcome.timedOut { line["timed_out"] = true }
                    let result = self.recorded(line, self.ok(["code": Int(outcome.code), "stdout": outcome.stdout,
                                                              "stderr": outcome.stderr, "timedOut": outcome.timedOut,
                                                              "truncated": outcome.truncated]))
                    reply(result.status, result.body)
                }
            }
            return true
        }
    }

    // MARK: HTTP entry point

    /// Optional local measurements keyed by the authenticated pane.
    public var runnerHold: ((String) -> String?)?
    public var onRunnerTurn: ((String, Data) -> Void)?

    /// Handles one request. `path` is the operation: /panes, /send, /read, /state, /watch, /label or /hook.
    public func handle(path: String, token: String?, body: Data) -> (status: Int, body: Data) {
        let op = path.split(separator: "?").first.map { String($0) }?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? ""
        // D15 (b): only while the owner has it switched on; otherwise the path is what it always was.
        if let expected = outsideToken, op == Outside.sender || op.hasPrefix(Outside.sender + "/") {
            return outside(op, token: token, expected: expected, body: body)
        }
        guard let token, let sender = panes.first(where: { $0.token == token }) else {
            return unknownCaller(["op": op], error(401, "unknown or missing X-Dojo-Token"))
        }
        let args: [String: Any]
        if body.isEmpty {
            args = [:]
        } else if let parsed = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            args = parsed
        } else {
            return recorded(["op": op, "from": sender.name], error(400, "body must be a JSON object"))
        }
        // A hook is the pane reporting on itself; the state change it causes is what the record keeps.
        if op == "hook" {
            if sender.switchingRunner { return (200, Data()) }
            // The token chooses the pane. A hook cannot attach it to a different plan item.
            let deshiV1 = sender.kind == .deshi && sender.host.isEmpty && DeshiActivity.positiveInteger(args["v"]) == 1
            // Deshi posts turn measurements and state on one ordered channel.
            // Legacy senders can still post hooks without a sequence.
            let seq: Int64?
            if deshiV1 {
                guard let number = DeshiActivity.positiveInteger(args["seq"]),
                      number > (sender.progressSeq ?? 0) else { return (200, Data()) }
                seq = number
                if let assignment = sender.assignment {
                    guard DeshiActivity.uuid(args["assignment_id"]) == assignment else { return (200, Data()) }
                } else if args["assignment_id"] != nil {
                    return (200, Data())
                }
            } else {
                seq = Bus.jsonInt64(args["seq"]).flatMap { $0 >= 0 ? $0 : nil }
            }
            if args["hook_event_name"] as? String == "RunnerTurn" {
                guard sender.host.isEmpty, sender.kind.usesRunner, sender.state != .exited else {
                    return error(403, "Turn reports require a local Runner pane")
                }
                guard let report = RunnerTurn.filtered(args["turn"], excluding: panes.map(\.token)) else { return error(400, "Invalid turn measurements") }
                if deshiV1 { sender.progressSeq = seq }
                onRunnerTurn?(sender.name, report)
                return (200, Data())
            }
            // D38: an event `dojo hook agy` or `dojo statusline agy` posted, from a pane that is not agy's: an agy
            // run as a tool there, with that pane's token. Refused, and the record says so.
            if args["harness"] as? String == HarnessKind.agy.rawValue, sender.kind != .agy {
                return recorded(["op": op, "from": sender.name, "why": "an agy event from a \(sender.kind.rawValue) pane"],
                                error(403, "agy's hooks report for an agy pane only"))
            }
            applyHook(sender, args, deshiV1: deshiV1, incomingSeq: seq)
            return (200, Data())
        }
        var line: [String: Any] = ["op": op, "from": sender.name]
        if let name = args["pane"] as? String { line["pane"] = name }
        if let why = refusal(op, from: sender, args) { return recorded(line, error(403, why)) }
        let result: (status: Int, body: Data)
        switch op {
        case "panes":
            for p in panes { readUsage(p) }
            result = ok(["you": sender.name, "panes": panes.map { info($0).json }])
        case "take-task":
            guard let ticket = args["line"] as? String,
                  let task = sender.tasks.removeValue(forKey: ticket) else {
                return error(409, "Unknown or consumed assignment")
            }
            return ok(["task": task])
        case "new-task":
            guard sender.kind.isAgent, sender !== target(args),
                  coordinatorName == nil || sender.coordinator,
                  target(args)?.kind == .deshi else {
                return error(403, "Use a supervising pane and a separate Deshi worker")
            }
            result = send(from: sender, args, &line, newTask: true)
        case "send":
            result = send(from: sender, args, &line)
        case "read":
            result = read(args, &line)
        case "state":
            guard let target = target(args) else { return recorded(line, noPane(args)) }
            readUsage(target)
            result = ok(info(target).json)
        case "watch":
            result = watch(from: sender, args)
        case "label":
            result = label(sender, args, &line)
        default:
            result = error(404, "unknown operation '\(op)'; use panes, send, read, state, watch or label")
        }
        return recorded(line, result)
    }

    /// D15 (b): `/outside/send`, and nothing else. The sender is the route's, never the caller's.
    private func outside(_ op: String, token: String?, expected: String, body: Data) -> (status: Int, body: Data) {
        // The route has one operation; any other path is recorded as that, not in the caller's words (D35.6).
        var line: [String: Any] = ["op": op == "outside/send" ? "send" : "outside/other", "from": Outside.sender, "via": "outside"]
        guard let token, Outside.same(token, expected) else {
            return unknownCaller(line, error(401, "unknown or missing X-Dojo-Outside-Token"))
        }
        guard op == "outside/send" else { return recorded(line, error(404, "the outside route only sends: /outside/send")) }
        guard let args = (body.isEmpty ? [:] : (try? JSONSerialization.jsonObject(with: body))) as? [String: Any] else {
            return recorded(line, error(400, "body must be a JSON object"))
        }
        if let name = args["pane"] as? String { line["pane"] = name }
        // Free text only: a typed message (D21.5) is between panes, never from a program outside them.
        for field in Outside.paneOnly where args.keys.contains(field) {
            return recorded(line, error(400, "\(field) is not taken from outside Dojo: send free text only"))
        }
        let minute = now().addingTimeInterval(-60)
        outsideSent.removeAll { $0 < minute }
        guard outsideSent.count < Outside.perMinute else {
            return recorded(line, error(429, "more than \(Outside.perMinute) lines a minute from outside; try again later"))
        }
        let result = send(from: outsider, args, &line)
        if result.status == 200 { outsideSent.append(now()) }
        return recorded(line, result)
    }

    /// The operations a caller can name. A request that names anything else is recorded as `unknown`.
    static let operations: Set<String> = ["panes", "send", "read", "state", "watch", "label", "hook", "relay", "outside/other"]
    /// Lines a minute the record takes from callers with no valid token, all of them together.
    public static let unknownCallerLinesPerMinute = 6
    private var unknownCallerLines: [Date] = []
    private var unknownCallersLeftOut = 0

    /// Records a request that came with no valid token (D35.6). Any process on this Mac can make one, with a
    /// path of its own choosing and as often as it likes, so the record takes the operation only when it is
    /// one the bus has, and a few such lines a minute. What was left out is counted, and the count goes into
    /// the record once there is room again. The caller gets the same answer either way.
    private func unknownCaller(_ line: [String: Any], _ result: (status: Int, body: Data)) -> (status: Int, body: Data) {
        let minute = now().addingTimeInterval(-60)
        unknownCallerLines.removeAll { $0 < minute }
        guard unknownCallerLines.count < Bus.unknownCallerLinesPerMinute else {
            unknownCallersLeftOut += 1
            return result
        }
        unknownCallerLines.append(now())
        var line = line
        if let op = line["op"] as? String, !Bus.operations.contains(op) { line["op"] = "unknown" }
        if unknownCallersLeftOut > 0 {
            line["left_out"] = unknownCallersLeftOut
            unknownCallersLeftOut = 0
        }
        return recorded(line, result)
    }

    /// Once a minute has room again, the count of unknown callers the record left out, if no other such
    /// line has carried it.
    private func noteUnknownCallersLeftOut() {
        guard unknownCallersLeftOut > 0 else { return }
        let minute = now().addingTimeInterval(-60)
        unknownCallerLines.removeAll { $0 < minute }
        guard unknownCallerLines.count < Bus.unknownCallerLinesPerMinute else { return }
        unknownCallerLines.append(now())
        note(["op": "unknown", "outcome": "refused", "status": 401, "left_out": unknownCallersLeftOut,
              "reason": "requests with no valid token that the record left out"])
        unknownCallersLeftOut = 0
    }

    /// Records one operation with its outcome, and returns the result unchanged.
    private func recorded(_ line: [String: Any], _ result: (status: Int, body: Data)) -> (status: Int, body: Data) {
        var line = line
        if result.status == 200 {
            if line["outcome"] == nil { line["outcome"] = "ok" }
        } else {
            line["outcome"] = "refused"
            line["status"] = result.status
            line["reason"] = ((try? JSONSerialization.jsonObject(with: result.body)) as? [String: Any])?["error"] as? String ?? ""
            // A refused send keeps no text: nothing of it reached a pane.
            line["text"] = nil
        }
        note(line)
        return result
    }

    /// One line for the record. A field whose value is a nil optional is left out.
    private func note(_ line: [String: Any]) {
        guard let record else { return }
        record.append(line.filter { field in
            let mirror = Mirror(reflecting: field.value)
            return !(mirror.displayStyle == .optional && mirror.children.isEmpty)
        })
    }

    // MARK: operations

    /// Asks to hear once when the target next goes idle, reaches a prompt or exits. The reply gives its state
    /// now: a target that is idle already may never change, and then the request runs out.
    private func watch(from sender: Pane, _ args: [String: Any]) -> (status: Int, body: Data) {
        guard let target = target(args) else { return noPane(args) }
        guard target !== sender else { return error(400, "a pane cannot watch itself") }
        guard target.state != .exited else { return error(409, "\(target.name) has exited") }
        target.watchers.removeAll { $0.asker === sender }
        target.watchers.append((asker: sender, since: now()))
        return ok(["pane": target.name, "state": target.state.rawValue])
    }

    private func send(from sender: Pane, _ args: [String: Any], _ line: inout [String: Any], newTask: Bool = false) -> (status: Int, body: Data) {
        guard let target = target(args) else { return noPane(args) }
        guard target.state != .exited else { return error(409, "\(target.name) has exited") }
        guard target.kind != .runner else { return error(409, "\(target.name) is the model server, not a harness") }
        let text: String
        if let type = args["type"] {
            // D21.5: a typed message is checked here and becomes text; from then on it is a send like any other
            // (sanitised, capped, queued, held by the same guard, never approval). An unknown type is refused,
            // never passed on as text.
            guard args["text"] == nil else { return error(400, "a typed message takes fields, not text") }
            guard let type = type as? String else { return error(400, "type must be text") }
            switch Typed.render(type: type, fields: args["fields"]) {
            case .failure(let refusal): return error(400, refusal.reason)
            case .success(let typed):
                text = Delivery.sanitize(typed.text)
                // Kept apart for `dojo audit --type`, with secrets taken out as on any route out of the bus.
                let tokens = secretTokens
                line["type"] = type
                line["fields"] = typed.fields.mapValues { Redact.apply($0, tokens: tokens).text }
            }
        } else {
            text = Delivery.sanitize(args["text"] as? String ?? "")
        }
        guard !text.isEmpty else { return error(400, "text is empty") }
        guard text.count <= Bus.maxMessageLength else { return error(413, "text is longer than \(Bus.maxMessageLength) characters") }
        // The owner's choice (D21.2): the record keeps the text of each send. With secrets taken out, as on
        // any route out of the bus (D35.5): the record stays on disk for 30 days. What is typed into the
        // target is the text as sent.
        line["text"] = Redact.apply(text, tokens: secretTokens).text
        line["chars"] = text.count
        // Match before sanitizing. Removing controls or trimming a normal
        // message must never turn it into a command.
        let compact = !newTask && args["type"] == nil && args["text"] as? String == "/compact"
        let entry = QueuedMessage(sender: sender, text: text, newTask: newTask, compact: compact)
        if compact {
            line["action"] = "compact"
            guard sender.coordinator, sender.state != .exited, sender !== target else {
                return error(403, "Only the coordinator can compact another pane")
            }
            guard [.pi, .deshi, .claude, .codex, .agy].contains(target.kind) else {
                return error(409, "Compaction is unavailable for \(target.kind.title)")
            }
            if let reason = runnerHold?(target.name) { return error(409, reason) }
            readUsage(target)
            guard target.state == .idle, !target.turnOpen, !target.studioPending, target.queue.isEmpty, !target.hasDraft,
                  let io = target.io, readyForPaste(target, io),
                  target.kind == .pi || Composer.shownEmpty(kind: target.kind, screen: io.liveScreen(), columns: io.columns) else {
                return error(409, "Compact only between jobs with a free, empty composer")
            }
            // Admit only an immediate command. Never leave one waiting for
            // another job or a different coordinator.
            target.queue.append(entry)
            pasteBatch(target, io)
        } else {
            target.queue.append(entry)
            flush(target)
        }
        let delivered = !target.waiting.contains { $0.id == entry.id }
        line["message_id"] = entry.id
        line["outcome"] = delivered ? "delivered" : "queued"
        var result: [String: Any] = ["pane": target.name, "delivered": delivered, "queued": target.waiting.count, "state": target.state.rawValue]
        if delivered {
            if target.state == .running {
                result["note"] = "\(target.name) is busy; the message is in its input and it reads it when its current step ends."
            }
        } else if let reason = runnerHold?(target.name) {
            result["note"] = "Queued for \(target.name). Delivery on hold (\(reason))."
        } else if heldForUsage(target) {
            result["note"] = "Queued until the printed reset or an earlier recovery."
        } else if target.state == .prompt {
            result["note"] = "\(target.name) is at a prompt; the bus never types into a prompt. Queued until it is idle."
        } else if target.hasDraft {
            result["note"] = "the owner has unsent text in \(target.name); queued until it is sent, cleared, or the composer shows empty."
        } else if target.needsOwnerEnter {
            result["note"] = "awaiting the owner's Enter in \(target.name): owner typed before the paste and the composer's head is hidden."
        } else if let reason = target.enterHold {
            result["note"] = "Queued behind a message in \(target.name). Its Enter is held, \(reason)."
        } else if target.noComposer {
            result["note"] = "\(target.name) shows no composer on its screen (a dialog may be open there); the bus types only "
                + "into a composer it can see. Queued until one is back."
        } else {
            result["note"] = "\(target.name) is \(target.state.rawValue); queued until it is idle."
        }
        if let usage = target.usage, usage.exhausted {
            let warning = "\(target.name) shows a usage limit (\(usage.limit))."
            result["note"] = warning + ((result["note"] as? String).map { " " + $0 } ?? "")
            result["usage"] = usage.json
        }
        onChange?()
        return ok(result)
    }

    /// The record says who read whom and how many lines, never what the screen showed.
    private func read(_ args: [String: Any], _ line: inout [String: Any]) -> (status: Int, body: Data) {
        guard let target = target(args) else { return noPane(args) }
        let requested = (args["lines"] as? NSNumber)?.intValue ?? 40
        let lines = min(max(requested, 1), Bus.maxReadLines)
        // the rows and, for each, how many of the terminal's cells it uses within the width: two calls, since
        // the terminal gives no row's cells past its width (see `PaneIO.usedCells`). Redact counts a row by
        // the larger of that and its characters, so output between the two calls can only join more rows.
        let picked = Bus.lastRows(target.io?.screenText() ?? "", cells: target.io?.usedCells(last: lines), lines)
        let screen = Delivery.withoutUnicodeTags(picked.text)
        // D21.2: secrets are taken out of what leaves the bus, always; the pane's own screen is untouched.
        let clean = Redact.apply(screen, tokens: secretTokens, width: target.io?.columns ?? 0, cells: picked.cells)
        line["lines"] = screen.isEmpty ? 0 : screen.components(separatedBy: "\n").count
        line["redacted"] = clean.count
        return ok(["pane": target.name, "state": target.state.rawValue, "text": clean.text, "redacted": clean.count])
    }

    private func applyHook(_ pane: Pane, _ event: [String: Any], deshiV1: Bool, incomingSeq: Int64?) {
        let hookName = event["hook_event_name"] as? String
        let incomingSessionId: String? = (event["session_id"] as? String).flatMap { SessionId.isValid($0) ? $0 : nil }
        // DH8.1.1: reject any stale sequenced hook before mutating model, resume sessionId,
        // task progress, or pane lifecycle state.
        if let seq = incomingSeq, let prev = pane.progressSeq, seq <= prev {
            return
        }
        let previousState = pane.state
        let previousActivity = pane.activity
        defer {
            // A state transition already redrew the window.
            if deshiV1, pane.state == previousState, pane.activity != previousActivity { onChange?() }
        }
        if deshiV1, pane.state != .exited, incomingSeq != nil, let hookName,
           ["SessionStart", "UserPromptSubmit", "PermissionRequest", "PermissionResolved", "PostToolUse", "Stop"].contains(hookName) {
            var activity = pane.activity ?? DeshiActivity()
            if hookName != "UserPromptSubmit" && hookName != "SessionStart", let run = activity.run,
               let sent = event["run_id"], DeshiActivity.uuid(sent) != run { return }
            // A desktop acknowledgment is only an observation of the exact
            // choice this window already sent on the private connection.
            let desktop = pane.answered.map {
                hookName == "PermissionResolved" && event["by"] as? String == "desktop" &&
                $0.run == DeshiActivity.uuid(event["run_id"]) && $0.request == DeshiActivity.uuid(event["approval_id"]) &&
                $0.choice.rawValue == event["decision"] as? String
            } ?? false
            activity.observe(hookName, event, tokens: secretTokens, desktop: desktop)
            if let previous = pane.activity?.pending, activity.pending != previous {
                pane.decisions?.withdraw()
                pane.answered = nil
            }
            pane.activity = activity
        }
        // Deshi already took the answer. Only a matching decision clears
        // this request. Delivery still waits for a visible composer.
        if hookName == "PermissionResolved" {
            guard deshiV1, let incomingSeq else { return }
            pane.progressSeq = incomingSeq
            if pane.state == .prompt, previousActivity?.pending != nil,
               pane.activity?.pending == nil, pane.activity?.decision != nil {
                setState(pane.name, .running)
            }
            return
        }
        if hookName == "TaskProgress" {
            if pane.state != .exited {
                applyTaskProgress(pane, event, sessionId: incomingSessionId, seq: incomingSeq)
            }
            return
        }
        if let seq = incomingSeq {
            pane.progressSeq = seq
        }
        if pane.kind == .deshi {
            if hookName == "UserPromptSubmit" || hookName == "SessionStart" {
                pane.stop = nil
            } else if hookName == "Stop", let reason = event["reason"] as? String,
                      !reason.isEmpty, reason.count <= 64,
                      reason.allSatisfy({ $0.isLetter || $0 == "_" || $0 == " " }),
                      let count = event["count"] as? Int, let limit = event["limit"] as? Int {
                pane.stop = WorkerStop(reason: reason, count: count, limit: limit)
            }
        }
        if pane.state != .exited, let onStudioEntry, let entry = StudioEntry(event, tokens: secretTokens) {
            onStudioEntry(pane.name, entry)
        }
        // SessionStart may carry `model`; Claude Code's PostModelSwitch carries the new one as `to_model`.
        var named = (event["to_model"] ?? event["model"]) as? String
        // D29: a resumed Claude Code session's SessionStart names no model, and its transcript does. Only on this
        // Mac: a pane on a host has its transcript there.
        if named?.isEmpty ?? true, hookName == "SessionStart", pane.kind == .claude,
           pane.host.isEmpty, let path = event["transcript_path"] as? String {
            named = Transcript.lastModel(at: path)
        }
        if let model = named, !model.isEmpty, model != pane.model {
            pane.model = model
            onChange?()
        }
        pane.quietSince = nil
        // Not SessionStart/TaskProgress: a session with no turn yet has nothing to resume, and resuming it fails.
        if hookName != "SessionStart", let id = incomingSessionId, id != pane.sessionId {
            if pane.progressSessionId != id { pane.tasks.removeAll() }
            pane.sessionId = id
            onSession?()
        }
        // Keep Deshi checklist progress tied to the originating pane and active session.
        if hookName == "SessionStart" {
            pane.usage = nil
            pane.usageHold = UsageHold()
            pane.warnedCoordinator = nil
            pane.tasks.removeAll()
            if let id = incomingSessionId {
                if pane.progressSessionId != id {
                    pane.progressSessionId = id
                    if incomingSeq == nil { pane.progressSeq = nil }
                    if pane.taskProgress != nil && pane.taskProgress?.sessionId != id {
                        pane.taskProgress = nil
                        onChange?()
                    }
                }
            } else {
                pane.progressSessionId = nil
                if incomingSeq == nil { pane.progressSeq = nil }
                if pane.taskProgress != nil {
                    pane.taskProgress = nil
                    onChange?()
                }
            }
        } else if let id = incomingSessionId, pane.progressSessionId != id {
            pane.progressSessionId = id
            if incomingSeq == nil { pane.progressSeq = nil }
            if pane.taskProgress != nil && pane.taskProgress?.sessionId != id {
                pane.taskProgress = nil
                onChange?()
            }
        }
        // The harness took the composer (as a prompt, or as a local command or shell line that pi reports
        // as UserInputSubmitted): it is empty now, unless keys came after the Enter that sent it, in which
        // case the hook is for an earlier prompt and a newer draft is in the composer.
        // pi reports the editor submission separately: agent_start can arrive later, or start a
        // queued turn, while a new draft is already present.
        if let name = event["hook_event_name"] as? String,
           name == "UserInputSubmitted" || (name == "UserPromptSubmit" && pane.kind != .pi) {
            let prompt = event["prompt"] as? String
            var matchedBusPaste = false
            if let prompt, let idx = pane.busPastes.firstIndex(where: { Composer.sameText(prompt, $0) }) {
                pane.busPastes.remove(at: idx)
                matchedBusPaste = true
            }
            if !matchedBusPaste, !pane.typedSinceSubmit, !pane.enterPending, !pane.enterOwed,
               composerTookTheDraft(pane, prompt: prompt) {
                let wasDraft = pane.hasDraft
                pane.hasDraft = false
                if pane.ownerSubmitted && (prompt != nil || pane.kind == .pi || pane.busPastes.isEmpty) {
                    pane.ownerTypedUnproven = false
                    pane.ownerSubmitted = false
                }
                if wasDraft { onChange?() }
            }
        }
        // A submission the hook names: evidence for the owner's Enter only when it carries the text the bus
        // pasted AND comes after that Enter. A hook of an earlier prompt can come late, and an earlier prompt
        // can have had the very same text: a hook that was here before the Enter proves nothing about it.
        if let name = event["hook_event_name"] as? String,
           name == "UserInputSubmitted" || (name == "UserPromptSubmit" && pane.kind != .pi), pane.ownerEnterAfterPaste,
           let prompt = event["prompt"] as? String, let pasted = pane.pasted, Composer.sameText(prompt, pasted) {
            pane.hookCarriedThePaste = true
        }
        // The harness is at its composer: a turn ended, or the owner sent a prompt from it. The buffer the
        // terminal shows now is the harness's own, if a composer is on the screen: a hook can come late, while
        // an editor shows. Not at SessionStart, which a harness may report before it has drawn itself: a new
        // session only forgets what the one before it showed.
        if event["hook_event_name"] as? String == "SessionStart" { pane.harnessBuffer = nil }
        if let name = event["hook_event_name"] as? String, name != "SessionStart",
           name == "UserPromptSubmit" || HookMapping.next(event: name, notificationType: event["notification_type"] as? String, current: pane.state) == .idle,
           let screen = pane.io?.liveScreen(), let alternate = screen.alternate,
           Composer.shown(kind: pane.kind, lines: screen.lines, cursorLine: nil, afterPaste: true,
                          alternate: screen.alternate, columns: pane.io.flatMap { $0.columns > 0 ? $0.columns : nil }) == true {
            pane.harnessBuffer = alternate
        }
        guard pane.state != .exited,
              let name = event["hook_event_name"] as? String,
              let next = HookMapping.next(event: name, notificationType: event["notification_type"] as? String, current: pane.state)
        else { return }
        // Before the state changes: a prompt reported twice is one prompt.
        let attention: Attention? = next == .prompt && pane.state != .prompt ? .prompt
            : next == .idle && pane.turnOpen ? .finished : nil
        if next == .running { pane.turnOpen = true }
        if next == .idle { pane.turnOpen = false }
        // Here, not in setState: after the still-screen rule the state does not change, and an asker who
        // watched again is waiting for exactly this.
        if attention == .finished { tellWatchers(of: pane, "\(pane.name) finished its turn.") }
        setState(pane.name, next)
        if name == "Stop" || name == "Interrupt" { onStudioTurnEnded?(pane.name) }
        if let attention { onAttention?(pane.name, attention) }
    }

    /// One listener for the life of a local interactive Deshi. The shell uses
    /// exec, so its original process number must match the connecting program.
    public func launchEnvironment(_ plan: LaunchPlan, from base: [String: String], pid: @escaping () -> Int32) -> [String: String] {
        var env = Launcher.paneEnvironment(from: base, adding: plan.environment)
        guard plan.offersDecisions, let name = plan.environment["DOJO_PANE"], let p = pane(named: name),
              p.host.isEmpty, p.kind == .deshi, !p.unrestricted, p.token == plan.environment["DOJO_TOKEN"] else { return env }
        p.decisions?.stop()
        p.answered = nil
        p.decisions = ApprovalSocket(pid: pid) { [weak self, weak p] bytes in
            guard let self, let p else { return nil }
            // Refresh after the listener has taken or dropped the offer.
            DispatchQueue.main.async { [weak self] in self?.onChange?() }
            guard let bytes, let card = DeshiApproval.decode(bytes, tokens: self.secretTokens) else { return nil }
            // The request hook travels separately and may arrive slightly later.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak p, id = card.id] in
                guard let p, p.decisions?.card?.id == id, self?.approval(p.name) == nil else { return }
                p.decisions?.withdraw()
            }
            return card
        }
        env["DOJO_DECIDE_SOCKET"] = p.decisions?.path
        return env
    }

    /// The window can see a command only while its connection and request agree.
    public func approval(_ name: String) -> DeshiApproval? {
        guard let p = pane(named: name), p.state == .prompt, !p.switchingRunner,
              let card = p.decisions?.card, let activity = p.activity, !activity.unattended,
              activity.stop == nil, activity.run == card.run, activity.pending?.tool == "bash",
              activity.pending?.id == card.request, p.answered == nil else { return nil }
        return card
    }

    /// Called only from the owner's controls. No bus operation dispatches here.
    /// A nil choice leaves the terminal in charge. A click never types a key.
    @discardableResult
    public func decide(_ name: String, card id: UUID, choice: DeshiApproval.Choice?) -> Bool {
        guard let p = pane(named: name), let card = approval(name), card.id == id else { return false }
        guard let choice else { p.decisions?.withdraw(); return true }
        guard p.decisions?.answer(id, choice) == true else { return false }
        p.answered = (card.request, card.run, choice)
        return true
    }

    /// Desktop only. A review is bound to the pane that supplied the session.
    public func deshiReview(_ name: String, issue: IssueLink?, target: RunnerRoles.Target?) -> DeshiReview? {
        guard let pane = pane(named: name), pane.kind == .deshi, pane.host.isEmpty,
              pane.assignment == issue?.assignment else { return nil }
        return DeshiReview(pane: ObjectIdentifier(pane), info: info(pane), issue: issue, target: target, tokens: secretTokens)
    }

    /// Match the exact plan and item in the desktop's open plan, or return nil.
    public var openItem: ((IssueLink) -> LinkedItemLookup?)?

    private func stillCurrent(_ review: DeshiReview) -> Bool {
        guard !Task.isCancelled, let current = pane(named: review.name) else { return false }
        return ObjectIdentifier(current) == review.pane && current.sessionId == review.session
            && current.assignment == review.issue?.assignment
    }

    public func changes(for review: DeshiReview, directory: String, diff: Bool) async -> DeshiChanges.Result {
        guard let session = review.session, stillCurrent(review) else { return .unavailable }
        let workspace = directory.isEmpty ? NSHomeDirectory() : directory
        let result = await DeshiChanges.lookup(workspace: workspace, session: session, diff: diff, tokens: secretTokens)
        return stillCurrent(review) ? result : .unavailable
    }

    /// The plan and the history are independent. In particular a worker can have
    /// a question or a claim before its first session is available.
    public func activityDetails(for review: DeshiReview, directory: String, diff: Bool,
                                read: @escaping @Sendable (IssueLink) async -> LinkedItemLookup = {
                                    issue in
                                    await withCheckedContinuation { reply in
                                        Thread.detachNewThread {
                                            reply.resume(returning: LinkedItemLookup.read(store: issue.store, id: issue.id))
                                        }
                                    }
                                }) async -> String {
        let stale = "Activity unavailable."
        guard stillCurrent(review) else { return stale }
        let history = review.hasSession ? await changes(for: review, directory: directory, diff: diff).text
                                        : "No saved session yet."
        guard stillCurrent(review) else { return stale }
        guard let issue = review.issue else { return history }
        let answer: LinkedItemLookup
        func inWindow() -> LinkedItemLookup? {
            let item = openItem?(issue)
            if case .unavailable? = item, issue.store.hasPrefix("/") { return nil }
            return item
        }
        if let current = inWindow() {
            answer = current
        } else {
            let fromFolder = await read(issue)
            guard stillCurrent(review) else { return stale }
            answer = inWindow() ?? fromFolder
        }
        let tokens = secretTokens
        let task = await Task.detached { issue.reviewText(answer, tokens: tokens) }.value
        return stillCurrent(review) ? task + "\n\nSaved file changes\n" + history : stale
    }

    /// Every token of the bus's that a screen or a message may show: the panes', and the outside route's
    /// while it is on (D39, an outside read: it left the bus as it was).
    private var secretTokens: [String] { panes.map(\.token) + (outsideToken.map { [$0] } ?? []) }

    /// Whether a submission hook may end the draft hold (D39, an outside read). No text keys since the
    /// owner's last Enter is not enough: an Enter that accepts a completion leaves the draft unsent, and the
    /// hook can be for a message the harness had queued, the bus's own among them. Where the bus can read the
    /// composer, it must show it empty, or still show the prompt the hook names (the harness draws it again
    /// a moment later); otherwise the hold stays, and the composer showing empty ends it later (`flush`). A
    /// harness with no composer rule has only the hook, as before.
    private func composerTookTheDraft(_ p: Pane, prompt: String?) -> Bool {
        guard Composer.rule(for: p.kind) != nil, let io = p.io else { return true }
        let screen = io.liveScreen()
        if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return false }
        if Composer.shownEmpty(kind: p.kind, screen: screen, columns: io.columns) { return true }
        let cols = io.columns > 0 ? io.columns : nil
        guard let prompt, !prompt.isEmpty,
              let look = Composer.look(kind: p.kind, lines: screen.lines, cursorLine: nil,
                                       alternate: screen.alternate, columns: cols) else { return false }
        return Composer.sameText(look.composer, prompt)
    }

    /// Whether the composer's one row is what the harness writes there once the text has left it
    /// (`Composer.rowsOfAComposerTheTextLeft`), in a composer the bus can see and that is free.
    private func composerSaysTheTextLeft(_ p: Pane, _ io: PaneIO, _ screen: PaneScreen) -> Bool {
        let rows = Composer.rowsOfAComposerTheTextLeft(for: p.kind)
        guard !rows.isEmpty else { return false }
        let cursor = cursorEvidence.contains(p.kind) ? screen.cursorLine : nil
        let cols = io.columns > 0 ? io.columns : nil
        guard let free = Composer.look(kind: p.kind, lines: screen.lines, cursorLine: cursor,
                                       alternate: screen.alternate, columns: cols) else { return false }
        return rows.contains(free.composer)
    }

    /// Types the whole queue as one input if the pane is idle or running and the owner is not typing
    /// there and has nothing unsent. A running harness keeps the input in its own queue and reads it
    /// when its current step ends, which is sooner than the end of its turn.
    private func flush(_ p: Pane) {
        guard !p.studioPending, !p.switchingRunner else { return }
        if !p.queue.isEmpty { readUsage(p) }
        // An owed Enter goes first, and nothing more is typed on top of the text it is owed for.
        if p.enterOwed {
            pressOwedEnter(p)
            if p.enterOwed { return }
        }
        guard p.state == .idle || p.state == .running, !p.queue.isEmpty, p.pastedCount == 0, !p.enterPending, let io = p.io else { return }
        guard runnerHold?(p.name) == nil, readyForPaste(p, io) else { return }
        pasteBatch(p, io)
    }

    private func readyForPaste(_ p: Pane, _ io: PaneIO) -> Bool {
        if let last = p.lastOwnerInput, now().timeIntervalSince(last) < ownerQuietInterval { return false }
        // The bus's own Enter came just before: what it did (a turn, a dialog) is on the screen a moment later,
        // and the next message is looked at against that screen, not the one from before. A message that came
        // during another's submit delay went in right behind its Enter, on main as well (the second read of
        // #116); a tick later the screen has caught up.
        if let sent = p.enterSentAt, now().timeIntervalSince(sent) < enterSettleInterval { return false }
        // A hook ends a draft hold, but a turn the harness refuses fires none, and the owner's text is gone
        // from the composer all the same. The screen showing it empty ends the hold too (D18). Only after the
        // owner has been quiet, so a key not yet drawn cannot be missed.
        if p.hasDraft {
            // By the live screen, whose rows end at the pane's width (D37). The pane's whole text also gives
            // back what a wider pane once had beyond its right edge: words after the mark there made an
            // empty composer read as a draft, and the hold lasted until the owner next sent something.
            // Only in the buffer the harness draws itself in: a pager or an editor in the other one shows no
            // composer of the harness's, whatever its rows look like (D39).
            let screen = io.liveScreen()
            if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return false }
            // Or the harness's own row for a composer its text has left (D71): Claude Code's, once the
            // owner's prompt waits in its queue behind the turn. Only after the owner's Enter with no key of
            // theirs since; a key after it (Up, to edit what is queued) puts their words back, and that is a
            // draft again. Before, this hold lasted until Claude Code took the prompt from its queue, which
            // can be the rest of a long turn, for words that had been sent.
            guard Composer.shownEmpty(kind: p.kind, screen: screen, columns: io.columns)
                    || (!p.typedSinceSubmit && composerSaysTheTextLeft(p, io, screen)) else { return false }
            p.hasDraft = false
            p.typedSinceSubmit = false
        }
        // The bus types only into a composer it can see (D35.1). A permission prompt is known from a hook, and
        // a hook can be lost; any dialog takes the composer off the screen, hook or no hook. Unseen, the queue
        // waits and the next tick looks again.
        return !heldForUsage(p) && composerShown(p, io)
    }

    private func pasteBatch(_ p: Pane, _ io: PaneIO) {
        // A task ticket must arrive alone, after the current turn. Keep FIFO
        // order for follow-ups on either side of the assignment.
        let compact = p.queue[0].compact
        let assignment = p.queue[0].newTask
        if assignment && p.state == .running { return }
        let batch = assignment || compact ? p.queue.prefix(1) : p.queue.prefix { !$0.newTask && !$0.compact }
        let message: String
        if compact {
            message = "/compact"
        } else if assignment {
            // Keep the sender object until delivery, even across a rename.
            // Only delivered tickets belong to the current session.
            let entry = p.queue[0]
            let ticket = "[deshi-task:\(UUID().uuidString.lowercased())]"
            message = Delivery.line(from: entry.sender.name, text: ticket)
            p.tasks[message] = Delivery.line(from: entry.sender.name, text: entry.text)
        } else {
            message = batch.map { Delivery.line(from: $0.sender.name, text: $0.text) }.joined(separator: "\n")
        }
        p.pastedCount = batch.count
        p.pasted = message
        note(["op": "paste", "pane": p.name, "message_ids": batch.map(\.id)])
        io.write(Delivery.bytes(message, bracketedPaste: io.bracketedPasteEnabled))
        guard p.pastedCount > 0 else { return }
        if submitDelay > 0 {
            // Enter comes a moment later, and only if nothing changed meanwhile: a prompt that opened, or
            // owner keys typed after the paste, would make Enter send the wrong thing.
            p.enterPending = true
            let firstID = p.queue.first?.id
            let pasted = now()
            schedule(submitDelay) { [weak self, weak p, weak io] in
                // a pane closed meanwhile gets nothing more, and the record says nothing of it after its close (D39)
                guard let self, let p, p.enterPending, p.queue.first?.id == firstID,
                      self.panes.contains(where: { $0 === p }), !self.cancelStaleCompact(p) else { return }
                p.enterPending = false
                let cancelled = p.enterCancelled
                p.enterCancelled = false
                let textAfter = p.lastOwnerText.map { $0 > pasted } ?? false
                let keysAfter = p.lastOwnerInput.map { $0 > pasted } ?? false
                if cancelled {
                    // The owner emptied the composer: nothing of the bus's is left to send.
                    self.finishPaste(p, .dropped("the owner emptied the composer"))
                    self.note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the owner emptied the composer"])
                } else if p.ownerEnterAfterPaste, let io, self.ownersEnterSettledIt(p, io) {
                    // dropped there: theirs sent the text, or left a draft of their own
                } else if textAfter {
                    // The owner's words are in that composer now: the bus never sends them (D26).
                    self.finishPaste(p, .dropped("the owner typed after the paste"))
                    self.note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the owner typed after the paste"])
                } else if p.state == .idle || p.state == .running, !p.hasDraft, !keysAfter, let io {
                    switch self.afterPasteDecision(p, io) {
                    case .send(let headHidden):
                        if p.noComposer { p.noComposer = false }
                        self.recordBusPaste(p, p.pasted)
                        io.write(Delivery.enter)
                        if !headHidden {
                            p.ownerTypedUnproven = false
                            p.ownerSubmitted = false
                        }
                        self.finishPaste(p, .delivered)
                        self.note(["op": "enter", "pane": p.name, "outcome": "sent"])
                        self.enterStartedATurn(p)
                    case .needsOwnerEnter:
                        p.enterOwed = true
                        p.pastedAt = pasted
                        p.needsOwnerEnter = true
                        if p.noComposer { p.noComposer = false }
                        self.note(["op": "enter", "pane": p.name, "outcome": "owed",
                                   "why": "owner typed before paste and composer head is hidden; owner's Enter needed"])
                        self.onChange?()
                    case .wait(let why):
                        p.enterOwed = true
                        p.pastedAt = pasted
                        self.holdEnter(p, why: why)
                    }
                } else {
                    p.enterOwed = true
                    p.pastedAt = pasted
                    self.note(["op": "enter", "pane": p.name, "outcome": "owed",
                               "why": keysAfter ? "owner keys after the paste" : "the pane is \(p.state.rawValue)"])
                }
                self.flush(p)
            }
        } else {
            recordBusPaste(p, p.pasted)
            io.write(Delivery.enter)
            finishPaste(p, .delivered)
            note(["op": "enter", "pane": p.name, "outcome": "sent"])
            enterStartedATurn(p)
        }
        onChange?()
    }

    /// The bus's Enter went out: the harness has a prompt, so the pane is running (a shell has no turns). Only
    /// then, and through setState, so the record has the change (D39, an outside read: the paste set it, with
    /// no record, and a dropped Enter left the pane running till its screen had been still for 15 seconds).
    private func enterStartedATurn(_ p: Pane) {
        // with no submit delay (the tests' own setting) the Enter goes with the paste and the bus reads no
        // screen between them, as before; with one, the next message waits for the screen after this Enter
        if submitDelay > 0 { p.enterSentAt = now() }
        if p.kind != .shell { setState(p.name, .running) }
    }

    /// The Enter the bus owed is pressed, or no longer its to press: nothing of its waits in the composer,
    /// so the header has nothing to say about one (D35.1).
    private enum Disposition {
        case delivered
        case dropped(String)
    }

    /// The only path out of the queue. Record the identities before retiring
    /// them, including on exit while an Enter is pending or held.
    private func retire(_ p: Pane, count: Int, as disposition: Disposition) {
        guard count > 0 else { return }
        let batch = p.queue.prefix(count)
        var senders: [String] = []
        for entry in batch where !senders.contains(entry.sender.name) { senders.append(entry.sender.name) }
        var line: [String: Any] = ["pane": p.name, "senders": senders, "messages": count, "message_ids": batch.map(\.id)]
        switch disposition {
        case .delivered:
            if let onStudioEntry, let paste = p.pasted, !batch.contains(where: { $0.compact }) {
                // Use the sender label that reached the terminal, even across a rename.
                let message = p.tasks[paste] ?? paste
                onStudioEntry(p.name, StudioEntry(delivered: message, tokens: secretTokens))
            }
            line["op"] = "deliver"
            line["chars"] = p.pasted?.count
            line["posture"] = p.posture
        case .dropped(let reason):
            line["op"] = "drop"
            line["why"] = reason
            if let message = p.pasted { p.tasks.removeValue(forKey: message) }
        }
        note(line)
        p.queue.removeFirst(count)
        p.pastedCount = 0
        p.pasted = nil
        if case .dropped(let reason) = disposition {
            // A sender may have been renamed or closed. A notice is identified
            // by its origin, never by the words a sender chose to write.
            var notified = Set<ObjectIdentifier>()
            for entry in batch where !entry.notice {
                if notified.insert(ObjectIdentifier(entry.sender)).inserted {
                    tell(entry.sender, about: p, "Message to \(p.name) not sent because \(reason).")
                }
            }
        }
    }

    private func endQueue(_ p: Pane, why: String) {
        retire(p, count: p.queue.count, as: .dropped(why))
        p.enterOwed = false
        p.enterPending = false
        p.enterCancelled = false
        p.enterHold = nil
        p.needsOwnerEnter = false
        p.noComposer = false
    }

    private func finishPaste(_ p: Pane, _ disposition: Disposition) {
        retire(p, count: p.pastedCount, as: disposition)
        p.look = nil
        p.ownerEnterAfterPaste = false
        p.hookCarriedThePaste = false
        p.settling = nil
        var changed = p.enterHold != nil
        p.enterHold = nil
        if p.needsOwnerEnter {
            p.needsOwnerEnter = false
            changed = true
        }
        if p.noComposer, p.queue.isEmpty {
            p.noComposer = false
            changed = true
        }
        if changed { onChange?() }
    }

    private enum AfterPasteDecision {
        case send(headHidden: Bool)
        case needsOwnerEnter
        case wait(String)
    }

    private func holdEnter(_ p: Pane, why: String) {
        guard p.enterHold != why else { return }
        p.enterHold = why
        p.noComposer = true
        note(["op": "enter", "pane": p.name, "outcome": "owed", "why": why,
              "message_ids": p.queue.prefix(p.pastedCount).map(\.id)])
        onChange?()
    }

    private func afterPasteDecision(_ p: Pane, _ io: PaneIO) -> AfterPasteDecision {
        if let reason = runnerHold?(p.name) { return .wait(reason) }
        guard Composer.rule(for: p.kind) != nil else { return .send(headHidden: false) }
        let screen = io.liveScreen()
        if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return .wait("other terminal buffer") }
        let cursor = cursorEvidence.contains(p.kind) ? screen.cursorLine : nil
        let cols = io.columns > 0 ? io.columns : nil
        guard let after = Composer.holding(kind: p.kind, lines: screen.lines, cursorLine: cursor,
                                           pasted: p.pasted ?? "", before: p.look,
                                           alternate: screen.alternate, columns: cols) else {
            if cursor != nil, Composer.holding(kind: p.kind, lines: screen.lines, cursorLine: nil,
                    pasted: p.pasted ?? "", before: p.look, alternate: screen.alternate, columns: cols) != nil {
                return .wait("cursor outside composer")
            }
            if Composer.look(kind: p.kind, lines: screen.lines, cursorLine: cursor,
                             alternate: screen.alternate, columns: cols) != nil {
                return .wait("waiting for the paste to appear")
            }
            return .wait("no composer on the screen")
        }
        updateUsage(p, screen, after)
        if heldForUsage(p) { return .wait("usage limit reached") }
        if let before = p.look, !Composer.footerUnchanged(after.under, since: before.under, kind: p.kind) {
            return .wait(after.under.count > before.under.count ? "new row below composer" : "composer footer changed")
        }
        if p.ownerTypedUnproven, after.headHidden { return .needsOwnerEnter }
        return .send(headHidden: after.headHidden)
    }

    /// D35.1: whether the bus may type into the pane, going by its screen. True for a harness the bus has no
    /// composer rule for (pi, a shell), as before. The first miss of a hold goes into the record and the pane's
    /// header says so, since a composer drawn in a way the bus does not know would otherwise hold a queue
    /// without a word.
    private func composerShown(_ p: Pane, _ io: PaneIO, afterPaste: Bool = false, record: Bool = true) -> Bool {
        let screen = io.liveScreen()
        let cursor = cursorEvidence.contains(p.kind) ? screen.cursorLine : nil
        let cols = io.columns > 0 ? io.columns : nil
        var shown = true
        if Composer.rule(for: p.kind) == nil {
            // no rule for this harness: typed into as before
        } else if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home {
            // not the buffer the harness draws itself in: a pager or an editor is showing
            shown = false
        } else if afterPaste {
            shown = Composer.shown(kind: p.kind, lines: screen.lines, cursorLine: cursor, afterPaste: true,
                                   pasted: p.pasted, before: p.look,
                                   alternate: screen.alternate, columns: cols) ?? true
        } else {
            // what the composer and the rows under it look like now is what the Enter is pressed against
            p.look = Composer.look(kind: p.kind, lines: screen.lines, cursorLine: cursor,
                                   alternate: screen.alternate, columns: cols)
            shown = p.look != nil
        }
        if shown == p.noComposer {
            p.noComposer = !shown
            if !shown, record { note(["op": "hold", "pane": p.name, "why": "no composer on the screen", "messages": p.queue.count]) }
            onChange?()
        }
        return shown
    }

    /// What the owner's Enter after the bus's paste did (D35.1). Enter alone does not say: in a harness it
    /// can accept a completion, or answer a dialog.
    private enum OwnersEnter {
        /// It sent the bus's text: a free composer on the screen is empty, or shows the harness's own row
        /// for a message it has queued; or a hook after that Enter reported a submission that carried the
        /// text, and the composer holds nothing of the paste.
        case sentIt
        /// A free composer holds the bus's paste in an edited form (it shares a run of characters with it):
        /// the owner's draft now, whatever a hook said. Or it holds other text and no hook proved a
        /// submission.
        case leftADraft
        /// The composer still holds the bus's text, or there is no composer on the screen (a dialog): nothing
        /// is known, and the bus's Enter stays owed.
        case unknown
    }

    private func ownersEnter(_ p: Pane, _ io: PaneIO) -> OwnersEnter {
        // For a harness with no composer rule Enter is all there is, as before.
        guard Composer.rule(for: p.kind) != nil, let text = p.pasted else { return .sentIt }
        // The screen first. Where it shows no free composer (a dialog, the other buffer, text over several
        // rows), or one that still holds the bus's text, only a hook can say the text was sent.
        let hook: OwnersEnter = p.hookCarriedThePaste ? .sentIt : .unknown
        let screen = io.liveScreen()
        if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return hook }
        let cursor = cursorEvidence.contains(p.kind) ? screen.cursorLine : nil
        let cols = io.columns > 0 ? io.columns : nil
        guard let free = Composer.look(kind: p.kind, lines: screen.lines, cursorLine: cursor,
                                       alternate: screen.alternate, columns: cols) else { return hook }
        if Composer.shownEmpty(kind: p.kind, screen: screen, columns: io.columns) { return .sentIt }
        // The harness's own row in a composer that holds no typed text: the pasted text has left it.
        if Composer.rowsOfAComposerTheTextLeft(for: p.kind).contains(free.composer) { return .sentIt }
        if Composer.holding(kind: p.kind, lines: screen.lines, cursorLine: cursor, pasted: text, before: p.look,
                            alternate: screen.alternate, columns: cols) != nil { return hook }
        // Other text in a free composer. What tells the owner's draft from anything the harness writes there
        // (a suggestion, a hint of its own) is the paste itself: text that shares a run of characters with
        // what the bus pasted is the paste, edited, in whatever part, and the owner's draft whatever a hook
        // said. Text with nothing of the paste in it is the owner's draft only when no hook after their
        // Enter proved the submission.
        if Composer.sharesARun(with: text, free.composer) { return .leftADraft }
        return p.hookCarriedThePaste ? .sentIt : .leftADraft
    }

    /// Drops the bus's Enter when the owner's own settled what it was for. A draft the owner's Enter left
    /// behind gets the draft hold, as text the owner typed does.
    private func ownersEnterSettledIt(_ p: Pane, _ io: PaneIO) -> Bool {
        let did = ownersEnter(p, io)
        guard did != .unknown else { return false }
        p.enterOwed = false
        if did == .sentIt {
            recordBusPaste(p, p.pasted)
            p.ownerTypedUnproven = false
            p.ownerSubmitted = false
        }
        finishPaste(p, did == .sentIt ? .delivered : .dropped("the owner left a draft"))
        if did == .leftADraft {
            p.hasDraft = true
            p.typedSinceSubmit = true
            p.ownerTypedUnproven = true
            onChange?()
        }
        note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the owner pressed Enter"])
        return true
    }

    /// The way back for an owed Enter whose footer changed for good (D35.1). The owner's status line can
    /// change in any word between the paste and the Enter ("1 shell" to "2 shells"), and the Enter was then
    /// owed for as long as it read differently. While an Enter is owed and the composer holds exactly what
    /// the bus pasted, rows under it that show no sign of a dialog, are no more than before the paste, and
    /// have read the same in two looks at least the owner-quiet interval apart become the rows to compare
    /// against. A row that was added never does. What this lets through is a dialog that takes the place of
    /// a footer row, with no number, frame or key hint, and stays.
    private func footerSettled(_ p: Pane, _ io: PaneIO) -> Bool {
        guard let before = p.look, let pasted = p.pasted else { return false }
        let screen = io.liveScreen()
        if let home = p.harnessBuffer, let alternate = screen.alternate, alternate != home { return false }
        let cursor = cursorEvidence.contains(p.kind) ? screen.cursorLine : nil
        let cols = io.columns > 0 ? io.columns : nil
        guard let now = Composer.holding(kind: p.kind, lines: screen.lines, cursorLine: cursor, pasted: pasted,
                                         before: before, alternate: screen.alternate, columns: cols),
              now.under.count <= before.under.count else {
            p.settling = nil
            return false
        }
        let rows = now.under.map(Composer.parts)
        guard let settling = p.settling, settling.rows == rows else {
            p.settling = (rows, self.now())
            return false
        }
        guard self.now().timeIntervalSince(settling.since) >= ownerQuietInterval else { return false }
        p.look = Composer.Look(composer: before.composer, under: now.under, headHidden: before.headHidden)
        p.settling = nil
        return composerShown(p, io, afterPaste: true, record: false)
    }

    /// D26: the Enter the guard held back, pressed once the pane is idle or running and the owner has been quiet.
    /// Never when owner text came after the paste: then the composer holds their words too.
    /// A role change or a new turn during the echo delay must not grant a
    /// command to the next job. Leave any visible text for the owner.
    @discardableResult
    private func cancelStaleCompact(_ p: Pane) -> Bool {
        guard let entry = p.queue.first, entry.compact,
              !entry.sender.coordinator || entry.sender.state == .exited || p.state != .idle || p.turnOpen
        else { return false }
        p.enterPending = false
        p.enterOwed = false
        p.hasDraft = !p.enterCancelled
        p.enterCancelled = false
        finishPaste(p, .dropped("coordinator or idle state changed before compaction"))
        return true
    }

    private func pressOwedEnter(_ p: Pane) {
        guard !cancelStaleCompact(p), let io = p.io else { return }
        if let typed = p.lastOwnerText, let pasted = p.pastedAt, typed > pasted {
            p.enterOwed = false
            finishPaste(p, .dropped("the owner typed after the paste"))
            note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the owner typed after the paste"])
            return
        }
        // Once the owner has been quiet: the screen has caught up with their keys by then. A hook that comes
        // right after their Enter, while a dialog they answered is still drawn, cannot settle what the Enter
        // did before the composer is back (D39: the pane's change to running at that hook flushes it).
        if let last = p.lastOwnerInput, now().timeIntervalSince(last) < ownerQuietInterval { return }
        // The owner pressed Enter over the bus's text, and it is gone, or no longer the bus's.
        if p.ownerEnterAfterPaste, ownersEnterSettledIt(p, io) { return }
        guard p.state == .idle || p.state == .running, !p.hasDraft else { return }
        // What is left of the paste (D39, an outside read): keys that add no text, Backspace or Escape, take
        // it out of the composer, or part of it, and the owner's own Enter is not the only way it goes. Gone,
        // there is nothing to press Enter on, and an Enter owed for it held every later message for good;
        // edited, it is the owner's draft now. Read as after the owner's Enter, and only where the owner's keys
        // came after the paste: without them an empty composer is one the harness has not drawn the text in yet.
        if Composer.rule(for: p.kind) != nil, let keys = p.lastOwnerInput, let pasted = p.pastedAt, keys > pasted {
            switch ownersEnter(p, io) {
            case .sentIt:
                p.enterOwed = false
                p.ownerTypedUnproven = false
                finishPaste(p, .dropped("the composer no longer holds the paste"))
                note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the composer no longer holds the paste"])
                onChange?()
                return
            case .leftADraft:
                p.enterOwed = false
                finishPaste(p, .dropped("the owner edited the paste"))
                p.hasDraft = true
                p.typedSinceSubmit = true
                p.ownerTypedUnproven = true
                note(["op": "enter", "pane": p.name, "outcome": "dropped", "why": "the owner edited the paste"])
                onChange?()
                return
            case .unknown:
                break
            }
        }
        var decision = afterPasteDecision(p, io)
        if case .wait = decision, footerSettled(p, io) {
            decision = afterPasteDecision(p, io)
        }
        switch decision {
        case .needsOwnerEnter:
            p.enterHold = nil
            if !p.needsOwnerEnter {
                p.needsOwnerEnter = true
                note(["op": "enter", "pane": p.name, "outcome": "owed",
                      "why": "owner typed before paste and composer head is hidden; owner's Enter needed"])
                onChange?()
            }
            if p.noComposer {
                p.noComposer = false
                onChange?()
            }
            return
        case .wait(let why):
            holdEnter(p, why: why)
            return
        case .send(let headHidden):
            let unproven = p.ownerEnterAfterPaste
            p.enterOwed = false
            recordBusPaste(p, p.pasted)
            io.write(Delivery.enter)
            if !headHidden && !unproven {
                p.ownerTypedUnproven = false
                p.ownerSubmitted = false
            }
            finishPaste(p, .delivered)
            if unproven {
                p.hasDraft = true
                p.typedSinceSubmit = false
            }
            note(["op": "enter", "pane": p.name, "outcome": "sent", "late": true])
            enterStartedATurn(p)
            onChange?()
        }
    }

    // MARK: helpers

    private func pane(named name: String) -> Pane? { panes.first { $0.name == name } }

    private func target(_ args: [String: Any]) -> Pane? {
        (args["pane"] as? String).flatMap(pane(named:))
    }

    private func info(_ p: Pane) -> Info {
        var result = Info(name: p.name, kind: p.kind, host: p.host, state: p.state, queued: p.waiting.count, model: p.model, draft: p.hasDraft,
             noComposer: p.noComposer, needsOwnerEnter: p.needsOwnerEnter, role: role(of: p)?.rawValue ?? "",
             reads: panes.filter { p.mayRead.contains(ObjectIdentifier($0)) }.map(\.name),
             label: displayedLabel(p), since: p.stateSince, idleFlag: idleFlag(of: p), progress: p.taskProgress, stop: p.stop, deshiSession: p.kind == .deshi ? p.sessionId : nil, enterHold: p.enterHold, usage: p.usage)
        result.activity = p.activity
        return result
    }

    private static func jsonInt(_ raw: Any?) -> Int? {
        guard let raw, type(of: raw) != Bool.self else { return nil }
        if let n = raw as? NSNumber {
            #if canImport(Darwin)
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            #endif
            return n.intValue
        }
        return raw as? Int
    }

    private static func jsonInt64(_ raw: Any?) -> Int64? {
        guard let raw, type(of: raw) != Bool.self else { return nil }
        if let n = raw as? NSNumber {
            #if canImport(Darwin)
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
            #endif
            return n.int64Value
        }
        if let n = raw as? Int64 { return n }
        if let n = raw as? Int { return Int64(n) }
        return nil
    }

    private func applyTaskProgress(_ pane: Pane, _ event: [String: Any], sessionId: String?, seq: Int64?) {
        guard let sessionId else { return }
        guard let total = Bus.jsonInt(event["total"]),
              let done = Bus.jsonInt(event["done"]),
              total >= 0 else { return }
        if let seq {
            // Sequenced hook: reject any out-of-order snapshot (seq <= last applied seq),
            // and allow a strictly newer seq to advance session binding even if TaskProgress
            // arrives ahead of its SessionStart.
            if let prev = pane.progressSeq, seq <= prev {
                return
            }
            pane.progressSeq = seq
            pane.progressSessionId = sessionId
        } else if let bound = pane.progressSessionId, bound != sessionId {
            return
        } else {
            pane.progressSessionId = sessionId
        }
        let next: TaskProgress? = total == 0
            ? nil
            : TaskProgress(sessionId: sessionId, done: done, total: total, active: event["active"] as? String)
        if pane.taskProgress != next {
            pane.taskProgress = next
            onChange?()
        }
    }

    private func noPane(_ args: [String: Any]) -> (status: Int, body: Data) {
        let name = args["pane"] as? String ?? ""
        return error(404, name.isEmpty ? "pane is missing" : "no pane named '\(name)'")
    }

    private func ok(_ object: [String: Any]) -> (status: Int, body: Data) {
        (200, (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data())
    }

    private func error(_ status: Int, _ message: String) -> (status: Int, body: Data) {
        (status, (try? JSONSerialization.data(withJSONObject: ["error": message], options: [.sortedKeys])) ?? Data())
    }

    /// What the Runner start script says it serves ("Serving REPO[:TAG] ..."), as the file's own name.
    static func servingLine(_ screen: String) -> String? {
        guard let line = screen.split(separator: "\n").first(where: { $0.hasPrefix("Serving ") }),
              let repo = line.dropFirst("Serving ".count).split(separator: " ").first else { return nil }
        return String(repo.split(separator: "/").last ?? repo)
    }

    /// The last `count` lines, trailing blanks removed.
    public static func lastLines(_ text: String, _ count: Int) -> String {
        lastRows(text, cells: nil, count).text
    }

    /// The last `count` rows of a pane's text, without the blanks at each row's end and the empty rows at
    /// the text's end, and for each of them its used cells where the pane gave them. `cells` is for the
    /// last rows of the text, however many the pane counted: the two are lined up from the end. A pane's
    /// text ends each row with a line break, which leaves one empty piece after the last row; it is not a
    /// row. Nil cells when any of the rows picked has none.
    public static func lastRows(_ text: String, cells: [Int]?, _ count: Int) -> (text: String, cells: [Int]?) {
        var pieces = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { pieces.removeLast() }
        var rows: [(text: String, cells: Int?)] = pieces.enumerated().map { i, line in
            var l = Substring(line)
            while let c = l.last, c == " " || c == "\r" || c == "\t" { l = l.dropLast() }
            let from = cells.map { i - (pieces.count - $0.count) }
            return (String(l), from.flatMap { $0 >= 0 ? cells?[$0] : nil })
        }
        while let last = rows.last, last.text.isEmpty { rows.removeLast() }
        let picked = rows.suffix(count)
        let used = picked.compactMap(\.cells)
        return (picked.map(\.text).joined(separator: "\n"), cells != nil && used.count == picked.count ? used : nil)
    }

    static func newToken() -> String {
        #if canImport(Security)
        var bytes = [UInt8](repeating: 0, count: 24)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "no random bytes")
        #else
        // Linux: the system generator reads the kernel's (getrandom).
        var generator = SystemRandomNumberGenerator()
        let bytes = (0..<24).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
        #endif
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

extension Bus {
    public enum StudioResult: Equatable {
        case submitted
        case refused(String)
        case inspectTerminal
    }

    /// The desktop alone has this entry point. Owner text never joins a peer batch.
    public func studioSend(_ name: String, text: String, completion: @escaping (StudioResult) -> Void) {
        guard let p = pane(named: name), p.kind.isAgent, let io = p.io,
              p.state == .idle, !p.turnOpen, !p.switchingRunner, !p.studioPending,
              !p.enterPending, !p.enterOwed, p.queue.isEmpty else {
            completion(.refused("Wait for a free pane or open Terminal.")); return
        }
        if let why = runnerHold?(name) { completion(.refused(why)); return }
        guard let message = StudioEditor.message(text) else {
            completion(.refused("Use plain text up to 64 KiB without control codes.")); return
        }
        let screen = io.liveScreen()
        guard !p.hasDraft, io.bracketedPasteEnabled,
              p.harnessBuffer == nil || screen.alternate == nil || p.harnessBuffer == screen.alternate,
              let editor = StudioEditor(kind: p.kind, screen: screen, columns: io.columns) else {
            completion(.refused("Check Terminal for a draft, menu or prompt.")); return
        }
        p.studioPending = true
        p.studioCancelled = false
        let token = p.token
        io.write(Delivery.bytes(message, bracketedPaste: true))

        func verify(_ attempts: Int) {
            schedule(0.12) { [weak self, weak p, weak io] in
                guard let self, let p, let io, self.pane(named: p.name) === p,
                      p.io === io, p.token == token, !p.studioCancelled,
                      p.state == .idle, !p.turnOpen, !p.switchingRunner,
                      self.runnerHold?(p.name) == nil, io.bracketedPasteEnabled else {
                    if let p, p.studioPending {
                        p.studioPending = false
                        // A cancelled paste can still be in the terminal. Protect it
                        // until the editor is proven empty or the owner clears it.
                        if p.token == token && p.state != .exited { p.hasDraft = true }
                    }
                    completion(.inspectTerminal)
                    return
                }
                let after = io.liveScreen()
                if editor.received(message, screen: after, columns: io.columns) {
                    p.studioPending = false
                    self.noteOwnerInput(p.name, .submit)
                    io.write(Delivery.enter)
                    self.enterStartedATurn(p)
                    completion(.submitted)
                } else if attempts > 0, after.alternate == screen.alternate {
                    verify(attempts - 1)
                } else {
                    p.studioPending = false
                    self.noteOwnerInput(p.name, .text)
                    completion(.inspectTerminal)
                }
            }
        }
        verify(10)
    }

    public func cancelStudioSend(_ name: String) {
        pane(named: name)?.studioCancelled = true
    }
}
