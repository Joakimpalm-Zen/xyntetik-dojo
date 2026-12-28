import Foundation

/// The picker explains each harness's permissions and remembers the owner's last choice.
public enum Permissions {
    /// The harness has permission prompts the tick can switch off.
    public static func canAsk(_ kind: HarnessKind) -> Bool {
        switch kind {
        case .claude, .codex, .agy, .deshi: true
        case .pi, .runner, .shell: false
        }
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
        switch kind {
        case .claude:
            return "Unticked, Claude asks before it runs a command or edits a file. Ticked, it acts without asking. "
                + "Remembered for Claude."
        case .codex:
            return "Unticked, Codex keeps its approvals and its sandbox. Ticked, it acts without asking, outside the "
                + "sandbox. Remembered for Codex."
        case .pi:
            return "pi has no permission prompts: it runs its tools without asking, ticked or not."
        case .agy:
            return "Unticked, Antigravity keeps its own permission prompts, and in its Auto mode runs shell commands in its "
                + "sandbox. Ticked, it approves every tool request without asking and runs commands outside the sandbox. "
                + "Remembered for Antigravity."
        case .deshi:
            return "Skip permission prompts lets Deshi act without asking except on truncated tool calls completed by Runner. This choice is remembered.\n"
                + "Unattended runs tools automatically and refuses requests that need approval. It leaves the saved Skip choice alone."
        case .runner, .shell:
            return ""
        }
    }

    /// The pane acts without the harness asking first; its header says so.
    public static func unrestricted(_ kind: HarnessKind, ticked: Bool) -> Bool {
        kind == .pi || (canAsk(kind) && ticked)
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
