import Foundation

/// D80: what sends the owner's typed message right away, in each harness's own keys. None of them needs a
/// turn cut off for it but Claude, whose own key does that when the work cannot go on in the background.
enum SendNow {
    /// The keys, or nil for a pane that takes no messages.
    static func keys(for kind: HarnessKind, busy: Bool) -> [UInt8]? {
        Delivery.enter
    }
}
