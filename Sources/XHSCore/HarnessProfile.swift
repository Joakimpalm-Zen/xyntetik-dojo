import Foundation

/// The terminal conventions observed for each harness. Parsing and delivery use the same description.
struct HarnessProfile: Sendable {
    enum Layout: Sendable { case ruled, codex, deshi, unknown }
    enum Usage: Sendable { case statusLine, codex, none }
    enum Submit: Sendable { case enter, claudeChord, agyToggle, unavailable }
    enum Permission: Sendable { case selectable, automatic, none }

    var title: String
    var permission: Permission
    var note = ""
    var submit: Submit = .enter
    var usage: Usage = .none
    var layout: Layout = .unknown
    var rule: Composer.Rule?
    var footerSetIn = true
    var pasteHints: [String] = []
    var queuedRows: [String] = []
    var standIn = "[Pasted text #"
}

extension HarnessKind {
    private static let profiles = Dictionary(uniqueKeysWithValues: allCases.map { ($0, $0.makeProfile()) })
    var profile: HarnessProfile { Self.profiles[self]! }

    private func makeProfile() -> HarnessProfile {
        switch self {
        case .claude:
            return HarnessProfile(title: "Claude", permission: .selectable,
                note: "Unticked, Claude asks before it runs a command or edits a file. Ticked, it acts without asking. "
                    + "Remembered for Claude.",
                submit: .claudeChord, usage: .statusLine, layout: .ruled,
                rule: .init(marks: ["❯", ">"], placeholders: []),
                pasteHints: ["paste again to expand"], queuedRows: ["Press up to edit queued messages"])
        case .codex:
            return HarnessProfile(title: "Codex", permission: .selectable,
                note: "Unticked, Codex keeps its approvals and its sandbox. Ticked, it acts without asking, outside the "
                    + "sandbox. Remembered for Codex.",
                usage: .codex, layout: .codex,
                rule: .init(marks: ["›"], placeholders: ["Ask Codex to do anything", "Ask a follow-up question"],
                            hintAfterPlaceholder: true),
                pasteHints: ["tab to queue message"], standIn: "[Pasted Content ")
        case .pi:
            return HarnessProfile(title: "pi", permission: .automatic,
                note: "pi has no permission prompts: it runs its tools without asking, ticked or not.")
        case .agy:
            return HarnessProfile(title: "Antigravity", permission: .selectable,
                note: "Unticked, Antigravity keeps its own permission prompts, and in its Auto mode runs shell commands in its "
                    + "sandbox. Ticked, it approves every tool request without asking and runs commands outside the sandbox. "
                    + "Remembered for Antigravity.",
                submit: .agyToggle, usage: .statusLine, layout: .ruled,
                rule: .init(marks: [">"], placeholders: Composer.agyModes), footerSetIn: false)
        case .deshi:
            return HarnessProfile(title: "Deshi", permission: .selectable,
                note: "Skip permission prompts lets Deshi act without asking except on truncated tool calls completed by Runner. This choice is remembered.\n"
                    + "Unattended runs tools automatically and refuses requests that need approval. It leaves the saved Skip choice alone.",
                layout: .deshi, rule: .init(marks: ["❯"], placeholders: []), footerSetIn: false)
        case .shell: return HarnessProfile(title: "Shell", permission: .none)
        case .runner: return HarnessProfile(title: "Runner", permission: .none, submit: .unavailable)
        }
    }
}

/// The picker explains each harness's permissions and remembers the owner's last choice.
public enum Permissions {
    /// The harness has permission prompts the tick can switch off.
    public static func canAsk(_ kind: HarnessKind) -> Bool {
        kind.profile.permission == .selectable
    }

    /// An unattended worker refuses prompts. Never turn a disabled picker
    /// tick into a permission bypass, including on reopen or downgrade.
    public static func launchModes(_ kind: HarnessKind, unrestricted: Bool, unattended: Bool)
        -> (unrestricted: Bool, unattended: Bool) {
        let worker = kind == .deshi && unattended
        return (unrestricted && !worker, worker)
    }

    /// What the tickbox does, in plain words, for the agent chosen.
    public static func note(_ kind: HarnessKind) -> String {
        kind.profile.note
    }

    /// The pane acts without the harness asking first; its header says so.
    public static func unrestricted(_ kind: HarnessKind, ticked: Bool) -> Bool {
        kind.profile.permission == .automatic || (canAsk(kind) && ticked)
    }

    /// The harnesses the owner last opened a pane of with the tick (one per line, in ~/.dojo/unrestricted),
    /// so the picker starts each the way it was last chosen. None on a fresh install.
    public static func remembered(_ file: URL) -> Set<HarnessKind> {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").compactMap { HarnessKind.fromSaved(String($0)) }.filter(canAsk))
    }

    /// Records the tick a pane of `kind` was opened with, and returns the harnesses now remembered.
    @discardableResult
    public static func remember(_ kind: HarnessKind, ticked: Bool, unattended: Bool = false, in file: URL) -> Set<HarnessKind> {
        var kinds = remembered(file)
        guard canAsk(kind), !unattended else { return kinds }
        if ticked { kinds.insert(kind) } else { kinds.remove(kind) }
        let text = kinds.map(\.rawValue).sorted().map { $0 + "\n" }.joined()
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = SavedPanes.writePrivate(Data(text.utf8), to: file, tempPrefix: "permissions")
        return kinds
    }
}

/// D80: what sends the owner's typed message right away, in each harness's own keys. None of them needs a
/// turn cut off for it but Claude, whose own key does that when the work cannot go on in the background.
enum SendNow {
    /// The keys, or nil for a pane that takes no messages.
    static func keys(for kind: HarnessKind, busy: Bool, agySendsImmediately: Bool = false) -> [UInt8]? {
        switch kind.profile.submit {
        // Enter waits for the answer to end. Ctrl-X Ctrl-S is its send-now on any terminal (Ctrl-Enter
        // needs extended keys), and sends from an idle composer too.
        case .claudeChord: return [0x18, 0x13]
        // Enter does what its Queued Messages setting says with a message for a busy agent, and Alt-M does
        // the opposite: Enter sends now with Send Immediately chosen, Alt-M with the default, Queue.
        case .agyToggle: return busy && !agySendsImmediately ? [0x1B, UInt8(ascii: "m")] : Delivery.enter
        // Enter already goes in at the next step of the turn.
        case .enter: return Delivery.enter
        case .unavailable: return nil
        }
    }

    /// Whether agy's settings file chooses Send Immediately. Anything else, an absent file or an absent key,
    /// is taken for its default, Queue.
    static func agySendsImmediately(_ settings: URL) -> Bool {
        guard let data = try? Data(contentsOf: settings),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return object["queuedMessages"] as? String == "send-immediately"
    }
}

/// Maps harness hook events to pane states.
/// Claude Code and Codex send their own hook events; the pi extension sends the same names.
public enum HookMapping {
    public static let promptNotifications: Set<String> = ["permission_prompt", "elicitation_dialog", "agent_needs_input"]

    /// The state after an event, or nil when the event does not change it.
    public static func next(event: String, notificationType: String?, current: PaneState) -> PaneState? {
        switch event {
        case "SessionStart": return .idle
        case "UserPromptSubmit": return .running
        case "PermissionRequest": return .prompt
        case "PostToolUse", "PostToolUseFailure": return .running
        case "Stop", "Interrupt": return .idle
        case "Notification":
            guard let type = notificationType else { return nil }
            if promptNotifications.contains(type) { return .prompt }
            if type == "idle_prompt" { return .idle }
            return nil
        default: return nil
        }
    }
}
