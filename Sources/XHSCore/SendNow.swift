import Foundation

/// D80: what sends the owner's typed message right away, in each harness's own keys. None of them needs a
/// turn cut off for it but Claude, whose own key does that when the work cannot go on in the background.
enum SendNow {
    /// The keys, or nil for a pane that takes no messages.
    static func keys(for kind: HarnessKind, busy: Bool, agySendsImmediately: Bool = false) -> [UInt8]? {
        switch kind {
        // Enter waits for the answer to end. Ctrl-X Ctrl-S is its send-now on any terminal (Ctrl-Enter
        // needs extended keys), and sends from an idle composer too.
        case .claude: return [0x18, 0x13]
        // Enter does what its Queued Messages setting says with a message for a busy agent, and Alt-M does
        // the opposite: Enter sends now with Send Immediately chosen, Alt-M with the default, Queue.
        case .agy: return busy && !agySendsImmediately ? [0x1B, UInt8(ascii: "m")] : Delivery.enter
        // Enter already goes in at the next step of the turn.
        case .codex, .pi, .deshi, .shell: return Delivery.enter
        case .runner: return nil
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
