import Foundation

public enum ItemKind: String, Sendable, CaseIterable {
    case project, segment, category, assignment
}

public enum ItemStatus: String, Codable, Sendable, CaseIterable {
    case open, partial, done, declined, deferred, killed

    /// Still work to do: what the sidebar counts.
    public var isOpen: Bool { self == .open || self == .partial }

    /// The plan's rule: these carry the open remainder, or the reason or reopen trigger.
    public var requiresNote: Bool { self == .partial || self == .declined || self == .deferred || self == .killed }
}

/// One answer offered with a question, and why it might be the one.
public struct OwnerOption: Codable, Equatable, Hashable, Sendable {
    public var label: String
    public var why: String?

    public init(_ label: String, why: String? = nil) {
        self.label = label
        self.why = why
    }
}

/// `owner_options` is one line, because an answer has spaces and a list entry may not. The separators
/// are what an answer may not hold. The first answer is the recommendation.
public enum OwnerOptions {
    public static let separator = " | "
    public static let whySeparator = " :: "
    public static let allowed = 2...4

    public static func parse(_ text: String?) -> [OwnerOption] {
        guard let text else { return [] }
        return text.components(separatedBy: separator).compactMap { part in
            let pieces = part.components(separatedBy: whySeparator).map { $0.trimmingCharacters(in: .whitespaces) }
            guard let label = pieces.first, !label.isEmpty else { return nil }
            let why = pieces.dropFirst().joined(separator: whySeparator)
            return OwnerOption(label, why: why.isEmpty ? nil : why)
        }
    }

    public static func render(_ options: [OwnerOption]) -> String {
        options.map { option in option.why.map { option.label + whySeparator + $0 } ?? option.label }.joined(separator: separator)
    }
}

/// One line of the picklist the app shows.
public struct PicklistRow: Equatable, Sendable, Identifiable {
    public var label: String
    public var why: String?
    public var recommended: Bool
    public var id: String { label }
}

extension Item {
    public var picklist: [PicklistRow] {
        ownerOptions.enumerated().map { PicklistRow(label: $1.label, why: $1.why, recommended: $0 == 0) }
    }

    /// A question filed before the rule. It is a defect to see, not a reason to stop the plan loading.
    public var lacksOptions: Bool { ownerDecision != nil && ownerOptions.isEmpty }

    /// The day the owner reported a problem with their action, and what they said.
    public var problem: (date: String, comment: String)? {
        guard let ownerProblem, ownerProblem.count > 12 else { return nil }
        return (String(ownerProblem.prefix(10)), String(ownerProblem.dropFirst(12)))
    }

    /// The day the owner asked to discuss, and what they said.
    public var discussion: (date: String, comment: String?)? {
        guard let ownerDiscuss else { return nil }
        let date = String(ownerDiscuss.prefix(10))
        let rest = ownerDiscuss.dropFirst(10)
        return (date, rest.hasPrefix(": ") ? String(rest.dropFirst(2)) : nil)
    }
}

extension Item {
    /// The ID as a card shows it: inside its own lane the project letter says nothing, so R5.5 is
    /// 5.5. Full in every other place, and on an item whose ID prefix is not its project.
    public func displayID(inLane: Bool) -> String {
        guard inLane, id.hasPrefix(project), id.dropFirst(project.count).first?.isNumber == true else { return id }
        return String(id.dropFirst(project.count))
    }
}

/// Which kind may sit under which. Moves refuse anything else; imported items may break it, as a warning.
public enum KindRules {
    public static func allows(_ child: ItemKind, under parent: ItemKind) -> Bool {
        switch child {
        case .project: return false
        case .segment: return parent == .project
        case .category: return parent == .segment
        case .assignment: return parent == .category || parent == .assignment
        }
    }

    /// The kind a new child takes; nil under nothing.
    public static func childKind(of parent: ItemKind) -> ItemKind {
        switch parent {
        case .project: return .segment
        case .segment: return .category
        case .category, .assignment: return .assignment
        }
    }
}

/// An inclusive span of 1-based source lines, written as `12-30`.
public struct LineSpan: Equatable, Hashable, Sendable, CustomStringConvertible {
    public var start: Int
    public var end: Int

    public init(start: Int, end: Int) {
        self.start = start
        self.end = end
    }

    public init?(_ text: String) {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let a = Int(parts[0]), let b = Int(parts[1]), a >= 1, b >= a else { return nil }
        self.init(start: a, end: b)
    }

    public var description: String { "\(start)-\(end)" }
}

public struct Item: Equatable, Sendable {
    public var id: String
    public var title: String
    public var kind: ItemKind
    public var project: String
    public var parent: String?
    public var rank: Int
    /// The item's place in the owner's priority queue, lowest first; nil when it is not queued.
    /// Sparse like rank, so a move rewrites one item. Closing an item takes it out.
    public var priority: Int? = nil
    public var status: ItemStatus
    /// The open remainder, or the reason or reopen trigger. Required where the status says so.
    public var statusNote: String?
    /// The date an item stopped being open, `YYYY-MM-DD`.
    public var closed: String?
    public var size: String?
    public var markers: [String]
    public var mentions: [String]
    public var blockedBy: [String]
    public var sameAs: [String]
    public var related: [String]
    public var runsOn: [String]
    public var repos: [String]
    public var reviewed: Bool
    /// The item whose span holds this item's text; set when the plan packs it into another paragraph.
    public var definedIn: String?
    /// The item that holds the plan ID this item also claims; set on a provisional `ID~L<line>` key.
    public var conflictsWith: String?
    public var sourceCommit: String?
    public var sourceSHA256: String?
    public var sourceLines: LineSpan?
    /// Why this item and everything under it waits. Whoever set it says when it ends.
    public var hold: String?
    /// A question only the owner can answer.
    public var ownerDecision: String?
    /// The answers offered with the question. Free text stays possible.
    public var ownerOptions: [OwnerOption]
    /// The owner wants to talk it through: `<date>` or `<date>: <comment>`.
    public var ownerDiscuss: String?
    /// Something only the owner can do.
    public var ownerAction: String?
    /// The owner tried the action and it did not work: `<date>: <comment>`. The item is back with the agents.
    public var ownerProblem: String?
    /// Who has this item, and since when. Set and cleared together.
    public var claimedBy: String?
    public var claimed: String?
    /// What proves a done item done, as typed words (Evidence): pr:633, commit:b3e87703, test:make-test,
    /// file:docs/x.md, or none (with a status note saying why).
    public var evidence: [String] = []
    /// The date a hold comes back on (YYYY-MM-DD). Surfaced by `bocka due`, never released by itself.
    public var holdUntil: String?
    /// The date the item's premise was last checked against reality, and how long that holds (30d,
    /// 8w, 3m; 30 days when unset). Separate from `reviewed`, which says only that the wording was read.
    public var verified: String?
    public var verifyEvery: String?
    public var body: String

    public init(id: String, title: String, kind: ItemKind, project: String, parent: String? = nil, rank: Int,
                status: ItemStatus = .open, statusNote: String? = nil, closed: String? = nil, size: String? = nil,
                markers: [String] = [], mentions: [String] = [], blockedBy: [String] = [], sameAs: [String] = [],
                related: [String] = [], runsOn: [String] = [], repos: [String] = [], reviewed: Bool = false, definedIn: String? = nil, conflictsWith: String? = nil,
                sourceCommit: String? = nil, sourceSHA256: String? = nil, sourceLines: LineSpan? = nil,
                hold: String? = nil, ownerDecision: String? = nil, ownerOptions: [OwnerOption] = [], ownerDiscuss: String? = nil, ownerAction: String? = nil, ownerProblem: String? = nil, claimedBy: String? = nil,
                claimed: String? = nil, body: String = "") {
        self.id = id
        self.title = title
        self.kind = kind
        self.project = project
        self.parent = parent
        self.rank = rank
        self.status = status
        self.statusNote = statusNote
        self.closed = closed
        self.size = size
        self.markers = markers
        self.mentions = mentions
        self.blockedBy = blockedBy
        self.sameAs = sameAs
        self.related = related
        self.runsOn = runsOn
        self.repos = repos
        self.reviewed = reviewed
        self.definedIn = definedIn
        self.conflictsWith = conflictsWith
        self.sourceCommit = sourceCommit
        self.sourceSHA256 = sourceSHA256
        self.sourceLines = sourceLines
        self.hold = hold
        self.ownerDecision = ownerDecision
        self.ownerOptions = ownerOptions
        self.ownerDiscuss = ownerDiscuss
        self.ownerAction = ownerAction
        self.ownerProblem = ownerProblem
        self.claimedBy = claimedBy
        self.claimed = claimed
        self.body = body
    }
}

public struct Note: Equatable, Sendable {
    /// The file name without `.md`: `<nn>-<slug>`.
    public var name: String
    public var title: String
    public var sourceCommit: String?
    public var sourceSHA256: String?
    public var sourceLines: LineSpan?
    public var body: String

    public init(name: String, title: String, sourceCommit: String? = nil, sourceSHA256: String? = nil,
                sourceLines: LineSpan? = nil, body: String = "") {
        self.name = name
        self.title = title
        self.sourceCommit = sourceCommit
        self.sourceSHA256 = sourceSHA256
        self.sourceLines = sourceLines
        self.body = body
    }
}

extension Note {
    /// The `<nn>` of the file name: the note's place in the source.
    public var number: String { String(name.prefix { $0.isNumber }) }
}

/// The typed links a person or agent can set. `blocks` is never stored: it is the reverse of blocked_by.
public enum LinkType: String, Codable, Sendable, CaseIterable {
    case blockedBy = "blocked_by"
    case sameAs = "same_as"
    case related

    public var keyPath: WritableKeyPath<Item, [String]> {
        switch self {
        case .blockedBy: return \.blockedBy
        case .sameAs: return \.sameAs
        case .related: return \.related
        }
    }
}
