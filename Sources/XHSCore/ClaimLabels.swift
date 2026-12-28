import Foundation
import BockaCore

/// A snapshot for all local panes. Read only the fields needed for labels.
/// A missing or unreadable plan replaces the previous snapshot with no IDs.
enum ClaimLabels {
    typealias Snapshot = [String: [String]]

    /// Built once each: a pattern written where it is used is built again every time that line runs,
    /// here once for every item of the plan at every read of its claims.
    private enum Pattern {
        nonisolated(unsafe) static let itemID = #/[A-Z]{1,3}[0-9]+[a-z]?(?:\.[0-9]+[a-z]?)*/#
        nonisolated(unsafe) static let itemIDInText = #/\b[A-Z]{1,3}[0-9]+[a-z]?(?:\.[0-9]+[a-z]?)*\b/#
        nonisolated(unsafe) static let more = #/\+[0-9]+/#
        nonisolated(unsafe) static let moreAtTheEnd = #/(?:^|\s)\+[0-9]+$/#
    }

    static func snapshot(_ items: [Item]) -> Snapshot {
        var result = Snapshot()
        for item in items where item.status == .open {
            if let name = item.claimedBy, !name.isEmpty, item.id.wholeMatch(of: Pattern.itemID) != nil {
                result[name, default: []].append(item.id)
            }
        }
        return result
    }

    /// An older Bocka sent a comma-separated list, sometimes ending in
    /// "+N". A note may add words, but cannot supply another item list.
    static func note(_ text: String) -> String? {
        if text.isEmpty { return "" }
        let withoutIDs = text.replacing(Pattern.itemIDInText, with: "")
        if withoutIDs == text, text.wholeMatch(of: Pattern.more) == nil { return text }
        let remainder = withoutIDs.replacing(Pattern.moreAtTheEnd, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,·:-"))
        return remainder.isEmpty ? nil : remainder
    }

    static func read(environment: [String: String] = ProcessInfo.processInfo.environment) -> Snapshot? {
        let config = BockaConfig.standard(environment: environment)
        guard let plan = StoreLocation.resolve(flag: nil, environment: environment, config: config),
              let store = try? Store.load(plan.url) else { return nil }
        return snapshot(store.claims())
    }
}

/// Standalone Bocka still uses its external tool. A hosted plan shares the window's bus.
@MainActor public final class PlanTransport: PushTransport {
    private weak var bus: Bus?
    public init(_ bus: Bus) { self.bus = bus }

    public nonisolated func send(_ messages: [PushMessage]) {
        Task { @MainActor [weak self] in
            guard let bus = self?.bus else { return }
            for message in messages { bus.planNotice(to: message.pane, text: message.text) }
        }
    }
}
