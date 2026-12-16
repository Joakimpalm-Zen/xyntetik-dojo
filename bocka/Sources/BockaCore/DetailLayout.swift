import Foundation

/// The parts of the detail pane, in the order it draws them. The text comes first: it is what an item
/// is, and everything else is about it.
public enum DetailSection: String, CaseIterable, Sendable {
    case text, strip, waiting, conflicts, dependencies, mentions, history
}

/// A field that stays out of the pane while it is empty, until someone asks for it.
public enum DetailField: String, CaseIterable, Sendable {
    case hold, ownerDecision, ownerAction, blockedBy, sameAs, related

    public var label: String {
        switch self {
        case .hold: return "Hold"
        case .ownerDecision: return "Owner decision"
        case .ownerAction: return "Owner action"
        case .blockedBy: return "Blocked by"
        case .sameAs: return "Same as"
        case .related: return "Related"
        }
    }

    public var isWaiting: Bool { self == .hold || self == .ownerDecision || self == .ownerAction }

    func isSet(on item: Item) -> Bool {
        switch self {
        case .hold: return item.hold != nil
        case .ownerDecision: return item.ownerDecision != nil
        case .ownerAction: return item.ownerAction != nil
        case .blockedBy: return !item.blockedBy.isEmpty
        case .sameAs: return !item.sameAs.isEmpty
        case .related: return !item.related.isEmpty
        }
    }
}

/// One name and value of the strip under the text.
public struct DetailFact: Equatable, Sendable, Identifiable {
    public var name: String
    public var value: String
    public var id: String { name }
}

/// What the strip says: short facts, and the longer lines nothing else on the pane shows.
public struct DetailStrip: Equatable, Sendable {
    public var facts: [DetailFact] = []
    public var lines: [String] = []
}

extension Store {
    /// The strip. Size is on the badges, and an item's own hold or question is in its own field, so
    /// neither is said twice. A wait that comes from an ancestor has no field here, so its text stays.
    public func detailStrip(of item: Item) -> DetailStrip {
        var strip = DetailStrip()
        func add(_ name: String, _ value: String?) {
            if let value { strip.facts.append(DetailFact(name: name, value: value)) }
        }
        func say(_ readiness: Readiness) -> String {
            if readiness.source != item.id, let text = readiness.text { strip.lines.append("\(readiness.short): \(text)") }
            return readiness.short
        }
        add("Kind", item.kind.rawValue)
        add("Status", item.status.rawValue)
        let readiness = readiness(of: item)
        add("Ready", readiness.isReady ? (item.reviewed ? "ready" : "ready, not reviewed") : say(readiness))
        if let cause = waitingCause(of: item), cause.state != readiness.state { add("Waiting", say(cause)) }
        add("Closed", item.closed)
        add("Parent", item.parent)
        if !item.runsOn.isEmpty { add("Runs on", item.runsOn.joined(separator: ", ")) }
        if !item.repos.isEmpty { add("Repos", item.repos.joined(separator: ", ")) }
        // Proof of a done, a hold's wake date, the last check of the premise
        if !item.evidence.isEmpty { add("Evidence", item.evidence.joined(separator: ", ")) }
        add("Wakes", item.holdUntil)
        if let verified = item.verified { add("Verified", "\(verified), every \(item.verifyEvery ?? WakeDate.defaultInterval)") }
        add("Source lines", item.sourceLines?.description)
        add("Source commit", item.sourceCommit.map { String($0.prefix(12)) })
        return strip
    }

    /// The fields the pane draws: those with a value, then what was asked for.
    public func shownFields(of item: Item, wanted: Set<DetailField>) -> [DetailField] {
        DetailField.allCases.filter { $0.isSet(on: item) || wanted.contains($0) }
    }

    /// The fields that can still be asked for.
    public func hiddenFields(of item: Item, wanted: Set<DetailField>) -> [DetailField] {
        let shown = shownFields(of: item, wanted: wanted)
        return DetailField.allCases.filter { !shown.contains($0) }
    }
}
