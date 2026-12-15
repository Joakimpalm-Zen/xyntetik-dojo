import Foundation

/// D80: what sends the owner's typed message right away, in each harness's own keys. None of them needs a
/// turn cut off for it but Claude, whose own key does that when the work cannot go on in the background.
enum SendNow {
    /// The keys, or nil for a pane that takes no messages.
    static func keys(for kind: HarnessKind, busy: Bool) -> [UInt8]? {
        switch kind {
        // Enter waits for the answer to end. Ctrl-X Ctrl-S is its send-now on any terminal (Ctrl-Enter
        // needs extended keys), and sends from an idle composer too.
        case .claude: return [0x18, 0x13]
        // Enter keeps a message in the queue until the turn ends; Alt-M sends it the other way. Alt-M does
        // the opposite of the Queued Messages setting, so this is for its default, Queue.
        case .agy: return busy ? [0x1B, UInt8(ascii: "m")] : Delivery.enter
        // Enter already goes in at the next step of the turn.
        case .codex, .pi, .deshi, .shell: return Delivery.enter
        case .runner: return nil
        }
    }
}
