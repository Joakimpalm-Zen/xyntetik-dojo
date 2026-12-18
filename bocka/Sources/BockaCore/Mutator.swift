#if os(Linux)
import CBockaLinux
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public enum MutationError: Error, Equatable, CustomStringConvertible {
    /// The operation is not allowed; nothing was written.
    case refused(String)
    /// A file differs from what was loaded; nothing was written and the store was reloaded.
    case changedOnDisk(String)

    public var description: String {
        switch self {
        case .refused(let reason): return reason
        case .changedOnDisk(let path): return "changed on disk: \(path). Nothing was written; the store was reloaded."
        }
    }
}

/// One file before and after. A nil side means the file does not exist on that side.
public struct FileChange: Codable, Equatable, Sendable {
    public var path: String
    public var before: [UInt8]?
    public var after: [UInt8]?
}

/// What one operation did, which is also how to take it back.
public struct ChangeSet: Codable, Equatable, Sendable {
    public var summary: String
    public var changes: [FileChange]
    public var createdID: String?
    /// The operation's name in the change log.
    public var operation = "edit"
    /// What the log records beyond the files, as a claim's TTL.
    public var logged: [FieldChange] = []

    public var isEmpty: Bool { changes.isEmpty }

    var inverse: ChangeSet {
        ChangeSet(summary: summary, changes: changes.map { FileChange(path: $0.path, before: $0.after, after: $0.before) }, operation: operation)
    }
}

/// Where a mark puts an item in the priority queue.
public enum QueuePlace: Codable, Equatable, Sendable {
    case first
    case end
    case before(String)
    case after(String)
}

public enum Position: Codable, Equatable, Sendable {
    case before(String)
    case after(String)
    case end
}

/// Fields to change; nil leaves a field alone. `size: .some(nil)` clears the size, and an empty
/// `markers` clears the plan's raw markers once a reviewer has turned them into typed fields.
/// `body` replaces the text. `bodyAddition` adds a paragraph to it, read under the write lock, so two
/// writers adding at once both stay. `keepsBody` refuses a `body` that drops most of the old text.
public struct ItemEdit: Codable, Equatable, Sendable {
    public var title: String?
    public var size: String??
    public var body: String?
    public var bodyAddition: String?
    public var keepsBody: Bool
    public var runsOn: [String]?
    public var repos: [String]?
    public var reviewed: Bool?
    public var markers: [String]?
    /// Proof added to, or corrected on, a done item.
    public var evidence: [String]?
    /// A wake date for the hold, the date the premise was checked ("today" allowed), and how long that
    /// holds. An empty string clears the field.
    public var holdUntil: String?
    public var verified: String?
    public var verifyEvery: String?

    public init(title: String? = nil, size: String?? = nil, body: String? = nil, bodyAddition: String? = nil, keepsBody: Bool = false,
                runsOn: [String]? = nil, repos: [String]? = nil, reviewed: Bool? = nil, markers: [String]? = nil,
                evidence: [String]? = nil, holdUntil: String? = nil, verified: String? = nil, verifyEvery: String? = nil) {
        self.evidence = evidence
        self.holdUntil = holdUntil
        self.verified = verified
        self.verifyEvery = verifyEvery
        self.title = title
        self.size = size
        self.body = body
        self.bodyAddition = bodyAddition
        self.keepsBody = keepsBody
        self.runsOn = runsOn
        self.repos = repos
        self.reviewed = reviewed
        self.markers = markers
    }
}

/// Fields of a note to change, as `ItemEdit` has them; nil leaves a field alone. The file name stays, so
/// whatever names the note goes on finding it.
public struct NoteEdit: Codable, Equatable, Sendable {
    public var title: String?
    public var body: String?
    public var bodyAddition: String?
    public var keepsBody: Bool

    public init(title: String? = nil, body: String? = nil, bodyAddition: String? = nil, keepsBody: Bool = false) {
        self.title = title
        self.body = body
        self.bodyAddition = bodyAddition
        self.keepsBody = keepsBody
    }
}

/// The one way a store changes, from the app and from the CLI. Every operation validates first,
/// writes as few files as it can, returns what it changed and leaves `store` freshly read from disk.
public struct Mutator {
    public let dir: URL
    /// Set for a copy of a plan on another machine: every operation is then sent there as a request
    /// and nothing is written here. The sender brings the copy up to the host before it answers.
    public var host: (any PlanRequestSender)?
    public private(set) var store: Store
    /// Set when the files changed but the log line could not be written. The change stands.
    public private(set) var logFailure: String?
    /// Every log entry this writer made, whether or not its line reached the log, for the app's push.
    public private(set) var written: [LogEntry] = []

    /// What was written since the last call, once.
    public mutating func takeWritten() -> [LogEntry] {
        defer { written = [] }
        return written
    }
    /// Renames without replacing, returning 0 or an errno. A field so a test can inject a failure.
    var exclusiveRename: (String, String) -> Int32 = { from, to in
        #if os(Linux)
        bocka_rename_exclusive(from, to)
        #else
        renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
        #endif
    }
    /// The change comes through Dojo's relay, so it is not the owner's: see `checkRelayed`.
    public var relayed = false
    /// An agent's done must carry evidence. The CLI sets it for every name but the owner's; the app
    /// writes as the owner, whose Done is the owner's word.
    public var requiresEvidence = false
    /// The refusal for a done with no proof: short, and exactly what to add.
    static func evidenceRule(_ id: String) -> String {
        "\(id) done needs evidence: add evidence=pr:<n> (or commit:<sha>, test:<target>, file:<path>), or evidence=none with note=\"why\""
    }
    private var writing = false
    /// Keeps each read of the plan for the next, so that a read takes again what did not change. Nil
    /// reads every file each time.
    public let keeper: ReadKeeper?
    private let lockDirectory: URL?
    private let actor: String
    private let today: () -> String
    private let now: () -> String

    public init(dir: URL, actor: String = "cli", today: @escaping () -> String = Mutator.utcDate,
                now: @escaping () -> String = Mutator.utcTimestamp, lockDirectory: URL? = nil, keeper: ReadKeeper? = nil) throws {
        self.dir = dir
        self.keeper = keeper
        // Explicit injection for library callers; the environment also reaches child CLI processes.
        let override = ProcessInfo.processInfo.environment["BOCKA_LOCK_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        self.lockDirectory = lockDirectory ?? override
        self.actor = actor
        self.today = today
        self.now = now
        store = try keeper?.load(dir) ?? Store.load(dir)
    }

    /// The same, on a plan that was read already (`PlanRead`): for a window, which has the plan read
    /// off its own thread and must not read it again here.
    public init(dir: URL, store: Store, actor: String = "cli", today: @escaping () -> String = Mutator.utcDate,
                now: @escaping () -> String = Mutator.utcTimestamp, lockDirectory: URL? = nil, keeper: ReadKeeper? = nil) {
        self.dir = dir
        self.keeper = keeper
        let override = ProcessInfo.processInfo.environment["BOCKA_LOCK_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        self.lockDirectory = lockDirectory ?? override
        self.actor = actor
        self.today = today
        self.now = now
        self.store = store
    }

    public static func utcTimestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    public static func utcDate() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    public mutating func reload() throws {
        store = try keeper?.load(dir) ?? Store.load(dir)
    }

    /// Takes a plan that was read elsewhere in place of reading it here: what `reload` does, for a
    /// window that has the plan read off its own thread.
    public mutating func take(_ read: Store) {
        store = read
    }

    /// One operation, done by the plan's host. This side then reads its copy, which the sender has
    /// brought up to the host, so what the window shows next is what the host has.
    private mutating func sendToHost(_ request: PlanRequest) throws -> ChangeSet {
        guard let host else { throw MutationError.refused("this plan is a copy and nothing sends its changes to the plan's host") }
        do {
            let set = try host.send(request, based: basis(of: request))
            try reload()
            return set
        } catch {
            // A refusal may be that the item changed on the host: the sender has filled the copy, so this is it as it is.
            try? reload()
            throw error
        }
    }

    // MARK: Operations

    @discardableResult
    public mutating func setStatus(_ id: String, _ status: ItemStatus, note: String? = nil, evidence: [String]? = nil) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setStatus(id: id, status: status, note: note, evidence: evidence)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        if relayed { try checkRelayed(item, closing: !status.isOpen) }
        let text = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if status.requiresNote, text.isEmpty {
            throw MutationError.refused("status \(status.rawValue) needs a note: the open remainder, or the reason or reopen trigger")
        }
        if status == .open, !text.isEmpty { throw MutationError.refused("status open takes no note") }
        try requireOneLine(text, "the note")
        // Proof belongs to a done; an agent's done must carry it, and "none" must say why
        if let evidence, !evidence.isEmpty {
            guard status == .done else { throw MutationError.refused("evidence is proof of a done, not of \(status.rawValue)") }
            try checkEvidence(evidence, note: text)
            item.evidence = evidence
        } else if status == .done, requiresEvidence, item.evidence.isEmpty {
            throw MutationError.refused(Mutator.evidenceRule(id))
        }
        if status == .open { item.evidence = [] }
        // The date an item stopped being open. Moving between closed statuses keeps it.
        if status.isOpen {
            item.closed = nil
        } else if item.status.isOpen {
            item.closed = today()
        }
        if !status.isOpen {
            item.claimedBy = nil
            item.claimed = nil
            item.ownerProblem = nil
            item.priority = nil
        }
        item.status = status
        item.statusNote = text.isEmpty ? nil : text
        if !item.evidence.isEmpty { try raiseFormat(StoreMarkerFile.evidenceFormat) }
        return try commit("\(id) status \(status.rawValue)", [item], operation: "set_status")
    }

    @discardableResult
    public mutating func reorder(_ id: String, _ position: Position) throws -> ChangeSet {
        if host != nil { return try sendToHost(.reorder(id: id, position: position)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard let parent = item.parent else { throw MutationError.refused("\(id) has no parent") }
        let current = store.children(of: parent).filter { $0.id != id }
        let index = try insertionIndex(position, id: id, siblings: current)
        if store.children(of: parent).firstIndex(where: { $0.id == id }) == index {
            return ChangeSet(summary: "\(id) reorder", changes: [])
        }
        let placed = place(&item, at: index, among: current)
        return try commit("\(id) reorder", placed, operation: "reorder")
    }

    @discardableResult
    public mutating func move(_ id: String, parent newParent: String, _ position: Position = .end) throws -> ChangeSet {
        if host != nil { return try sendToHost(.move(id: id, parent: newParent, position: position)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        // Among its own siblings: an imported item may break the kind rules and still be reordered.
        if newParent == item.parent { return try reorder(id, position) }
        if let reason = store.moveRefusal(id, parent: newParent) { throw MutationError.refused(reason) }
        guard let target = store.item(newParent) else { throw MutationError.refused("no item \(newParent)") }
        let siblings = store.children(of: newParent).filter { $0.id != id }
        let index = try insertionIndex(position, id: id, siblings: siblings)
        var descendants = Array(store.subtree(of: id).dropFirst())
        if target.project != item.project {
            item.project = target.project
            for n in descendants.indices { descendants[n].project = target.project }
        } else {
            descendants = []
        }
        item.parent = newParent
        return try commit("\(id) moved under \(newParent)", place(&item, at: index, among: siblings) + descendants, operation: "move")
    }

    @discardableResult
    public mutating func create(parent: String, title: String, size: String? = nil) throws -> ChangeSet {
        if host != nil { return try sendToHost(.create(parent: parent, title: title, size: size)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try requireWritable()
        guard let host = store.item(parent) else { throw MutationError.refused("no item \(parent)") }
        if !host.status.isOpen {
            throw MutationError.refused("\(parent) is \(host.status.rawValue); reopen it first")
        }
        if parent.contains("~") { throw MutationError.refused("\(parent) has a provisional key; give it a real ID first") }
        let clean = try checkedTitle(title)
        try checkSize(size)
        let id = store.nextID(under: host)
        let last = store.children(of: parent).last?.rank ?? 0
        let item = Item(id: id, title: clean, kind: KindRules.childKind(of: host.kind), project: host.project, parent: parent,
                        rank: last + 10, size: size, reviewed: true)
        var set = try commit("\(id) created", [item], operation: "create")
        set.createdID = id
        return set
    }

    /// Brings an archived item back under its own ID, as a held story is promised: the ID must
    /// be in the retired list, and the item file and the list without it are one write (undo restores
    /// both). The allocator keeps the number used either way, through the item or the list.
    @discardableResult
    public mutating func revive(_ id: String, parent: String, title: String, body: String = "", size: String? = nil) throws -> ChangeSet {
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try requireWritable()
        if store.item(id) != nil { throw MutationError.refused("\(id) is a live item; nothing to bring back") }
        guard store.retired.contains(id) else {
            throw MutationError.refused("\(id) was never retired; bocka new gives new work a new ID")
        }
        guard let host = store.item(parent) else { throw MutationError.refused("no item \(parent)") }
        if !host.status.isOpen {
            throw MutationError.refused("\(parent) is \(host.status.rawValue); reopen it first")
        }
        let clean = try checkedTitle(title)
        try checkSize(size)
        let last = store.children(of: parent).last?.rank ?? 0
        var item = Item(id: id, title: clean, kind: KindRules.childKind(of: host.kind), project: host.project, parent: parent,
                        rank: last + 10, size: size, reviewed: true)
        item.body = body.trimmingCharacters(in: .whitespacesAndNewlines)
        var retired = store.retired
        retired.files[id] = nil
        let path = Store.path(id: id, project: host.project)
        if read(path) != nil { throw MutationError.refused("\(path) is already on disk") }
        let list = try checkedCurrent(RetiredIDs.fileName)
        var set = ChangeSet(summary: "\(id) revived under \(parent)", changes: [
            FileChange(path: path, before: nil, after: try rendered(item)),
            FileChange(path: RetiredIDs.fileName, before: list, after: Array(retired.rendered().utf8)),
        ], operation: "revive")
        try apply(set, logAs: "revive")
        set.createdID = id
        return set
    }

    @discardableResult
    public mutating func edit(_ id: String, _ edit: ItemEdit) throws -> ChangeSet {
        if host != nil { return try sendToHost(.edit(id: id, edit: edit)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        if let title = edit.title { item.title = try checkedTitle(title) }
        if let size = edit.size {
            try checkSize(size)
            item.size = size
        }
        if let addition = edit.bodyAddition {
            let text = try checkedAddition(addition)
            try checkOwnText(item, "body+=")
            item.body = Mutator.adding(text, to: item.body)
        }
        if let body = edit.body, body != item.body {
            if edit.keepsBody {
                try checkOwnText(item, "body=")
                try checkKept(item.body, body, of: item.id)
            }
            item.body = body
            // The item now has text of its own, so the holder no longer speaks for it.
            if !body.isEmpty { item.definedIn = nil }
        }
        if let words = edit.runsOn {
            try checkWords(words, "runs_on")
            item.runsOn = words
        }
        if let words = edit.repos {
            try checkWords(words, "repos")
            item.repos = words
        }
        if let reviewed = edit.reviewed { item.reviewed = reviewed }
        if let words = edit.markers {
            for word in words where !["owner", "blocked", "hold"].contains(word) {
                throw MutationError.refused("bad marker \(word): use owner, blocked or hold")
            }
            // A bare owner marker would ask the owner for something with no picklist.
            if words.contains("owner"), !item.markers.contains("owner") { throw MutationError.refused(Mutator.picklistRule) }
            item.markers = words
        }
        // A wake date for a hold, and the date and interval of the last check of the premise
        if let text = edit.holdUntil {
            if text.isEmpty {
                item.holdUntil = nil
            } else {
                guard item.hold != nil else { throw MutationError.refused("hold_until needs a hold: set hold=\"why\" hold_until=\(text)") }
                item.holdUntil = try checkedDate(text, "hold_until")
            }
        }
        if let text = edit.verified {
            if text.isEmpty {
                item.verified = nil
                item.verifyEvery = nil
            } else {
                let date = text == "today" ? today() : try checkedDate(text, "verified")
                if let ahead = WakeDate.daysBetween(today(), date), ahead > 0 {
                    throw MutationError.refused("verified is the date it was checked, not a future one: \(date)")
                }
                item.verified = date
            }
        }
        if let text = edit.verifyEvery {
            if text.isEmpty {
                item.verifyEvery = nil
            } else {
                guard WakeDate.days(text) != nil else { throw MutationError.refused("verify_every is a number of days, weeks or months: 30d, 8w, 3m") }
                guard item.verified != nil else { throw MutationError.refused("verify_every needs verified: set verified=today verify_every=\(text)") }
                item.verifyEvery = text
            }
        }
        if (edit.holdUntil ?? "") != "" || (edit.verified ?? "") != "" || (edit.verifyEvery ?? "") != "" {
            try raiseFormat(StoreMarkerFile.wakeFormat)
        }
        if let words = edit.evidence {
            guard item.status == .done else { throw MutationError.refused("evidence is proof of a done; \(id) is \(item.status.rawValue)") }
            try checkEvidence(words, note: item.statusNote ?? "")
            item.evidence = words
            try raiseFormat(StoreMarkerFile.evidenceFormat)
        }
        return try commit("\(id) edited", [item], operation: "edit")
    }

    @discardableResult
    public mutating func editNote(_ name: String, _ edit: NoteEdit) throws -> ChangeSet {
        if host != nil { return try sendToHost(.editNote(name: name, edit: edit)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try requireWritable()
        guard var note = store.notes.first(where: { $0.name == name }) else { throw MutationError.refused("no note \(name)") }
        if let title = edit.title { note.title = try checkedTitle(title) }
        if let addition = edit.bodyAddition { note.body = Mutator.adding(try checkedAddition(addition), to: note.body) }
        if let body = edit.body, body != note.body {
            if edit.keepsBody { try checkKept(note.body, body, of: "note \(note.number)") }
            note.body = body
        }
        let path = "notes/\(name).md"
        let current = try checkedCurrent(path)
        let bytes: [UInt8]
        do { bytes = try note.rendered() } catch { throw MutationError.refused("\(error)") }
        let changes = current == bytes ? [] : [FileChange(path: path, before: current, after: bytes)]
        let set = ChangeSet(summary: "note \(note.number) edited", changes: changes, operation: "edit_note")
        if !set.isEmpty { try apply(set, logAs: "edit_note") }
        return set
    }

    /// Moves a note out of every view into `notes/retired/`, which the loader does not read. The new
    /// file is written before the old one goes, so a crash leaves two copies and never none.
    @discardableResult
    public mutating func retireNote(_ name: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.retireNote(name: name)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try requireWritable()
        guard let note = store.notes.first(where: { $0.name == name }) else { throw MutationError.refused("no note \(name)") }
        let held = store.items.filter { $0.definedIn == name }.map(\.id)
        if !held.isEmpty { throw MutationError.refused("note \(note.number) holds the text of \(held.joined(separator: ", "))") }
        let path = "notes/\(name).md"
        let bytes = try checkedCurrent(path)
        let set = ChangeSet(summary: "note \(note.number) retired", changes: [
            FileChange(path: "notes/retired/\(name).md", before: nil, after: bytes),
            FileChange(path: path, before: bytes, after: nil),
        ], operation: "retire_note")
        try apply(set, logAs: "retire_note")
        return set
    }

    @discardableResult
    public mutating func link(_ id: String, _ type: LinkType, _ target: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.link(id: id, type: type, target: target)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        if target == id { throw MutationError.refused("\(id) cannot link to itself") }
        guard store.item(target) != nil || store.retired.contains(target) else {
            throw MutationError.refused("no item \(target), and it is not in the retired list")
        }
        if type == .blockedBy {
            if store.ancestors(of: id).contains(target) {
                throw MutationError.refused("\(id): blocked_by its own ancestor \(target). The link means nothing.")
            }
            if store.ancestors(of: target).contains(id) {
                throw MutationError.refused("\(id): blocked_by its own descendant \(target). The link means nothing.")
            }
            if store.item(target)?.kind == .project {
                throw MutationError.refused("\(id): blocked_by the project \(target). A project cannot close first.")
            }
        }
        if type == .blockedBy, store.blockedByCycle(from: target, to: id) {
            throw MutationError.refused("\(target) is already blocked by \(id), directly or through others")
        }
        if !item[keyPath: type.keyPath].contains(target) { item[keyPath: type.keyPath].append(target) }
        return try commit("\(id) \(type.rawValue) \(target)", [item], operation: "link")
    }

    @discardableResult
    public mutating func unlink(_ id: String, _ type: LinkType, _ target: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.unlink(id: id, type: type, target: target)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard item[keyPath: type.keyPath].contains(target) else {
            throw MutationError.refused("\(id) has no \(type.rawValue) \(target)")
        }
        item[keyPath: type.keyPath].removeAll { $0 == target }
        return try commit("\(id) no longer \(type.rawValue) \(target)", [item], operation: "unlink")
    }

    /// Puts an open item in the owner's priority queue at `place`, or nil takes it out. Marking an
    /// item already queued at the end keeps its place. The first mark raises the store to format 8.
    @discardableResult
    public mutating func setPriority(_ id: String, _ place: QueuePlace?) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setPriority(id: id, place: place)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        let unchanged = ChangeSet(summary: "\(id) priority", changes: [])
        guard let place else {
            guard item.priority != nil else { return unchanged }
            item.priority = nil
            return try commit("\(id) priority off", [item], operation: "set_priority")
        }
        guard item.status.isOpen else {
            throw MutationError.refused("\(id) is \(item.status.rawValue): a closed item has no place in the priority queue")
        }
        if place == .end, item.priority != nil { return unchanged }
        let queue = store.priorityQueue()
        let others = queue.filter { $0.id != id }
        func spot(of target: String) throws -> Int {
            if target == id { throw MutationError.refused("\(id) cannot go next to itself") }
            guard let found = others.firstIndex(where: { $0.id == target }) else {
                throw MutationError.refused("\(target) is not in the priority queue")
            }
            return found
        }
        let index: Int
        switch place {
        case .first: index = 0
        case .end: index = others.count
        case .before(let target): index = try spot(of: target)
        case .after(let target): index = try spot(of: target) + 1
        }
        if item.priority != nil, queue.firstIndex(where: { $0.id == id }) == index { return unchanged }
        let placed = queuePlace(&item, at: index, among: others)
        try raiseFormat(StoreMarkerFile.priorityFormat)
        return try commit("\(id) priority \(index + 1)", placed, operation: "set_priority")
    }

    @discardableResult
    public mutating func setReviewed(_ id: String, _ reviewed: Bool) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setReviewed(id: id, reviewed: reviewed)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        item.reviewed = reviewed
        return try commit("\(id) reviewed \(reviewed)", [item], operation: "set_reviewed")
    }

    /// Holds an item and everything under it; nil releases it. A hold always says why.
    @discardableResult
    public mutating func setHold(_ id: String, _ reason: String?, until: String? = nil) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setHold(id: id, reason: reason, until: until)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        item.hold = try checkedText(reason, "a hold needs a reason")
        if item.hold == nil {
            // A released hold has no date to come back on
            if until != nil { throw MutationError.refused("hold_until needs a hold") }
            item.holdUntil = nil
        } else if let until {
            item.holdUntil = try checkedDate(until, "hold_until")
            try raiseFormat(StoreMarkerFile.wakeFormat)
        }
        return try commit(item.hold == nil ? "\(id) hold released" : "\(id) on hold", [item], operation: "set_hold")
    }

    /// A real calendar date, YYYY-MM-DD.
    private func checkedDate(_ text: String, _ field: String) throws -> String {
        guard WakeDate.date(text) != nil else { throw MutationError.refused("\(field) must be a date, YYYY-MM-DD: \(text)") }
        return text
    }

    /// The owner's rule: nothing asks them to decide without a picklist. Every way in comes through here.
    public static let picklistRule = "an owner decision needs two to four options in the same write, the recommended one first: "
        + "owner_decision=\"The question\" owner_options=\"Recommended :: why | Other\""

    private func checkedOptions(_ options: [OwnerOption]) throws -> [OwnerOption] {
        let clean = options.map { option -> OwnerOption in
            let why = option.why?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OwnerOption(option.label.trimmingCharacters(in: .whitespacesAndNewlines), why: why?.isEmpty == true ? nil : why)
        }
        guard OwnerOptions.allowed.contains(clean.count) else { throw MutationError.refused(Mutator.picklistRule) }
        if clean.contains(where: \.label.isEmpty) { throw MutationError.refused("an answer is empty") }
        if Set(clean.map(\.label)).count != clean.count { throw MutationError.refused("an answer appears twice") }
        for text in clean.flatMap({ [$0.label, $0.why].compactMap { $0 } }) {
            try requireOneLine(text, "an answer")
            if text.contains("|") || text.contains("::") { throw MutationError.refused("an answer cannot hold | or ::") }
        }
        return clean
    }

    private func checkEvidence(_ words: [String], note: String) throws {
        if let problem = Evidence.problem(with: words) { throw MutationError.refused("bad evidence: \(problem)") }
        if words == [Evidence.none], note.isEmpty {
            throw MutationError.refused("evidence=none needs note=\"why there is no proof\"")
        }
    }

    private func raiseFormat(_ format: Int) throws {
        do {
            try StoreFolder.raiseFormat(dir, to: format)
        } catch {
            throw MutationError.refused("\(error)")
        }
    }

    private func raisePicklistFormat() throws {
        do {
            try StoreFolder.raiseFormat(dir, to: StoreMarkerFile.picklistFormat)
        } catch {
            throw MutationError.refused("\(error)")
        }
    }

    /// A question only the owner can answer, with its answers; nil clears all of it.
    @discardableResult
    public mutating func setOwnerDecision(_ id: String, _ question: String?, options: [OwnerOption] = []) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setOwnerDecision(id: id, question: question, options: options)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        item.ownerDecision = try checkedText(question, "an owner decision needs its question")
        item.ownerOptions = item.ownerDecision == nil ? [] : try checkedOptions(options)
        item.ownerDiscuss = nil
        if item.ownerDecision != nil { try raisePicklistFormat() }
        return try commit(item.ownerDecision == nil ? "\(id) owner decision cleared" : "\(id) owner decision set", [item], operation: "set_owner_decision")
    }

    /// New answers for an open question. A question cannot go back to having none.
    @discardableResult
    public mutating func setOwnerOptions(_ id: String, _ options: [OwnerOption]) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setOwnerOptions(id: id, options: options)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard item.ownerDecision != nil else { throw MutationError.refused("\(id) has no owner decision to answer") }
        item.ownerOptions = try checkedOptions(options)
        item.ownerDiscuss = nil
        try raisePicklistFormat()
        return try commit("\(id) owner options set", [item], operation: "set_owner_options")
    }

    /// None of the answers will do: the question stays open, and the item says the owner wants to talk.
    @discardableResult
    public mutating func discuss(_ id: String, comment: String?) throws -> ChangeSet {
        if host != nil { return try sendToHost(.discuss(id: id, comment: comment)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard item.ownerDecision != nil else { throw MutationError.refused("\(id) has no owner decision to discuss") }
        let clean = comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        try requireOneLine(clean, "the comment")
        item.ownerDiscuss = clean.isEmpty ? today() : "\(today()): \(clean)"
        try raisePicklistFormat()
        return try commit("\(id) to discuss", [item], operation: "discuss")
    }

    /// Settles an open question, with one of its answers or free text. The answer stays in the body,
    /// where whoever picks the item up reads it, and the change log has the rest.
    @discardableResult
    public mutating func answerDecision(_ id: String, _ answer: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.answerDecision(id: id, answer: answer)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard let asked = item.ownerDecision else { throw MutationError.refused("\(id) has no owner decision to answer") }
        guard let text = try checkedText(answer, "an answer needs its text") else { throw MutationError.refused("an answer needs its text") }
        item.body = Mutator.adding("Owner's answer, \(today()): \(text) (asked: \(asked))", to: item.body)
        item.ownerDecision = nil
        item.ownerOptions = []
        item.ownerDiscuss = nil
        return try commit("\(id) answered", [item], operation: "answer")
    }

    // MARK: Pictures

    /// Copies a picture into the item's folder and adds the line that names it to the body, in one
    /// change: the picture is written first, and if the item cannot be written it is taken out again.
    /// The change log records the path, caption, size and sha256, never the bytes.
    @discardableResult
    public mutating func attachPicture(_ id: String, bytes: [UInt8], caption: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.attachPicture(id: id, bytes: Data(bytes), caption: caption)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        try checkOwnText(item, "a picture")
        let caption = caption.trimmingCharacters(in: .whitespaces)
        if caption.isEmpty { throw MutationError.refused("a picture needs a caption: --caption \"what it shows\"") }
        try requireOneLine(caption, "the caption")
        if caption.contains("]") || caption.contains("](") { throw MutationError.refused("a caption cannot hold ]") }
        if bytes.count > Pictures.maxBytes {
            throw MutationError.refused("the picture is \(bytes.count / 1_048_576) MB; the most is \(Pictures.maxBytes / 1_048_576) MB. Scale it first, for example: sips -Z 3000 file.png")
        }
        guard let kind = Pictures.kind(of: bytes) else {
            throw MutationError.refused("not a picture Bocka takes: PNG, JPEG, GIF, HEIC or WebP, read from the file's first bytes")
        }
        let folder = Pictures.folder(id: item.id, project: item.project)
        let name = Pictures.fileName(date: today(), caption: caption, kind: kind, existing: Pictures.usedNames(in: dir, folder: folder))
        let line = Pictures.Line(caption: caption, owner: item.id, file: name)
        item.body = Mutator.adding(line.text, to: item.body)
        return try commit("\(id) picture attached: \(name)", [item], operation: "attach",
                          logged: Mutator.pictureFields(id, line, bytes, attached: true),
                          files: [FileChange(path: "\(folder)/\(name)", before: nil, after: bytes)])
    }

    /// Takes a picture's line out of the body and moves its file to the item's removed folder, so no
    /// view shows it and undo brings it back; nothing deletes the bytes. A line whose file is gone is
    /// taken out alone.
    @discardableResult
    public mutating func detachPicture(_ id: String, file: String) throws -> ChangeSet {
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        let lines = item.pictures.filter { $0.file == file && $0.owner == item.id }
        let folder = Pictures.folder(id: item.id, project: item.project)
        let path = "\(folder)/\(file)"
        let url = dir.appendingPathComponent(path)
        let present = Pictures.isFileName(file) && FileManager.default.fileExists(atPath: url.path)
        guard !lines.isEmpty || present else { throw MutationError.refused("\(id) has no picture \(file)") }
        var files: [FileChange] = []
        var bytes: [UInt8] = []
        if present {
            // A placeholder the cloud has not delivered: ask for it, and refuse rather than wait for good.
            if !LocalFiles.ensure([url], availability: SystemFileAvailability(), wait: LocalFiles.defaultWait).isEmpty {
                throw MutationError.refused("\(path) is still in the cloud; try again once it has downloaded")
            }
            bytes = FileManager.default.contents(atPath: url.path).map { [UInt8]($0) } ?? []
            let removed = "\(folder)/\(Pictures.removedFolder)/\(file)"
            files = [FileChange(path: path, before: bytes, after: nil), FileChange(path: removed, before: nil, after: bytes)]
        }
        var kept: [Substring] = []
        for raw in item.body.split(separator: "\n", omittingEmptySubsequences: false) {
            if let line = Pictures.line(raw), line.owner == item.id, line.file == file { continue }
            kept.append(raw)
        }
        var body = kept.joined(separator: "\n")
        while body.contains("\n\n\n") { body = body.replacingOccurrences(of: "\n\n\n", with: "\n\n") }
        while body.hasSuffix("\n\n") { body.removeLast() }
        item.body = body
        let line = lines.first ?? Pictures.Line(caption: "", owner: item.id, file: file)
        return try commit("\(id) picture removed: \(file)", [item], operation: "detach",
                          logged: Mutator.pictureFields(id, line, present ? bytes : nil, attached: false), files: files)
    }

    /// What the change log keeps of a picture: where it is, its caption, its size and its sha256.
    private static func pictureFields(_ id: String, _ line: Pictures.Line, _ bytes: [UInt8]?, attached: Bool) -> [FieldChange] {
        var values: [(String, String)] = [("image", line.path)]
        if !line.caption.isEmpty { values.append(("image_caption", line.caption)) }
        if let bytes {
            values.append(("image_bytes", String(bytes.count)))
            values.append(("image_sha256", sha256Hex(bytes)))
        }
        return values.map { field, value in
            attached ? FieldChange(id: id, field: field, before: nil, after: .text(value))
                     : FieldChange(id: id, field: field, before: .text(value), after: nil)
        }
    }

    /// Something only the owner can do; nil clears it.
    @discardableResult
    public mutating func setOwnerAction(_ id: String, _ action: String?) throws -> ChangeSet {
        if host != nil { return try sendToHost(.setOwnerAction(id: id, action: action)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        item.ownerAction = try checkedText(action, "an owner action needs its text")
        // Asking the owner again answers the problem they reported.
        if item.ownerAction != nil { item.ownerProblem = nil }
        return try commit(item.ownerAction == nil ? "\(id) owner action cleared" : "\(id) owner action set", [item], operation: "set_owner_action")
    }

    /// The owner did what was asked and it is right: the item closes, and its text says who confirmed it.
    @discardableResult
    public mutating func confirmAction(_ id: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.confirmAction(id: id)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard let action = item.ownerAction else { throw MutationError.refused("\(id) has no owner action to confirm") }
        if let below = store.children(of: id).first(where: { $0.status.isOpen }) {
            throw MutationError.refused("\(id) has open work below it, starting with \(below.id)")
        }
        item.body = Mutator.adding("Owner confirmed, \(today()): \(action)", to: item.body)
        item.ownerAction = nil
        item.ownerProblem = nil
        if item.status.isOpen { item.closed = today() }
        item.claimedBy = nil
        item.claimed = nil
        item.status = .done
        item.statusNote = nil
        return try commit("\(id) confirmed by the owner", [item], operation: "confirm_action")
    }

    /// The owner tried what was asked and it did not work. The item goes back to the agents with the
    /// owner's words, and stays marked until someone asks again, closes it or clears the mark.
    @discardableResult
    public mutating func reportProblem(_ id: String, comment: String?) throws -> ChangeSet {
        if host != nil { return try sendToHost(.reportProblem(id: id, comment: comment)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        guard let action = item.ownerAction else { throw MutationError.refused("\(id) has no owner action to report on") }
        let clean = comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if clean.isEmpty { throw MutationError.refused("a problem needs a line saying what went wrong") }
        try requireOneLine(clean, "the comment")
        item.body = Mutator.adding("Owner reported a problem, \(today()): \(clean) (the step was: \(action))", to: item.body)
        item.ownerAction = nil
        item.ownerProblem = "\(today()): \(clean)"
        do {
            try StoreFolder.raiseFormat(dir, to: StoreMarkerFile.problemFormat)
        } catch {
            throw MutationError.refused("\(error)")
        }
        return try commit("\(id) has a problem from the owner", [item], operation: "report_problem")
    }

    /// Takes the owner's problem mark off an item, once it is dealt with.
    @discardableResult
    public mutating func clearOwnerProblem(_ id: String) throws -> ChangeSet {
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        item.ownerProblem = nil
        return try commit("\(id) owner problem cleared", [item], operation: "clear_owner_problem")
    }

    /// Takes an item that is ready. Two writers cannot both win: the second finds the file changed
    /// and is told who has it, and each writer reads the item back after its own write.
    /// `place` is the Dojo pane the claim comes from, logged with it (ClaimPlace) and never in the item.
    @discardableResult
    public mutating func claim(_ id: String, as name: String, ttl: String? = nil, place: ClaimPlace? = nil) throws -> ChangeSet {
        if host != nil { return try sendToHost(.claim(id: id, name: name, ttl: ttl, place: place)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        let clean = try checkedClaimant(name, ttl: ttl)
        if let place {
            try requireOneLine(place.pane, "the pane name")
            try requireOneLine(place.machine, "the machine")
        }
        let from = (place?.logged ?? [:]).sorted { $0.key < $1.key }.map { FieldChange(id: id, field: $0.key, before: nil, after: .text($0.value)) }
        let lease = (ttl.map { [FieldChange(id: id, field: ClaimLease.ttlField, before: nil, after: .text($0))] } ?? []) + from
        // The holder claiming again renews. Only the log changes: the lease lives there (ClaimLease).
        if item.claimedBy == clean {
            try requireWritable()
            let set = ChangeSet(summary: "\(id) renewed", changes: [], operation: "renew", logged: lease)
            writeLog(set, operation: set.operation, ids: [id])
            return set
        }
        if item.claimedBy != nil { throw refusedAsClaimed(item) }
        let readiness = store.readiness(of: item)
        guard readiness.isReady else { throw MutationError.refused("\(id) cannot be claimed: \(readiness.reason)") }
        // The marker first, and outside the change set: undoing one claim must not lower it under another.
        do {
            try StoreFolder.raiseFormat(dir, to: StoreMarkerFile.claimsFormat)
        } catch {
            throw MutationError.refused("\(error)")
        }
        item.claimedBy = clean
        item.claimed = today()
        let set: ChangeSet
        do {
            set = try commit("\(id) claimed by \(clean)", [item], operation: "claim", logged: lease)
        } catch MutationError.changedOnDisk(let path) {
            if let holder = store.item(id), holder.claimedBy != nil { throw refusedAsClaimed(holder) }
            throw MutationError.changedOnDisk(path)
        }
        if let holder = store.item(id), holder.claimedBy != clean { throw refusedAsClaimed(holder) }
        return set
    }

    /// Selects from a fresh snapshot and claims before releasing the same local write lock.
    /// An empty eligible group is not an error and writes no claim or log entry.
    public mutating func claimReady(project: String? = nil, runsOn: String? = nil,
                                    unreviewed: Bool = false, as name: String,
                                    ttl: String? = nil, place: ClaimPlace? = nil) throws -> ChangeSet? {
        let lock = try beginWrite(refresh: true)
        defer { endWrite(lock) }
        _ = try checkedClaimant(name, ttl: ttl)
        if let project, !store.projects.contains(where: { $0.id == project }) {
            throw MutationError.refused("no project \(project)")
        }
        let list = store.readyList(project: project, runsOn: runsOn)
        // The first ready item of the owner's priority queue goes before anything else
        guard let first = (unreviewed ? list.notReviewed : list.pickOrder).first else { return nil }
        return try claim(first.id, as: name, ttl: ttl, place: place)
    }

    private func checkedClaimant(_ name: String, ttl: String?) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { throw MutationError.refused("a claim needs a name") }
        try requireOneLine(clean, "the name")
        if let ttl, ClaimLease.seconds(ttl) == nil { throw MutationError.refused("bad ttl \(ttl): use 30m, 4h or 2d") }
        return clean
    }

    private func refusedAsClaimed(_ item: Item) -> MutationError {
        .refused("\(item.id) is already claimed by \(item.claimedBy ?? "someone") since \(item.claimed ?? "an unknown date")")
    }

    /// Clears a claim. Anyone may: the owner must be able to, and the log says who did.
    @discardableResult
    public mutating func release(_ id: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.release(id: id)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        var item = try editable(id)
        if relayed { try checkRelayedHolder(item) }
        item.claimedBy = nil
        item.claimed = nil
        return try commit("\(id) released", [item], operation: "release")
    }

    /// A new project: 1 to 3 capital letters that no ID has ever started with.
    @discardableResult
    public mutating func createProject(_ letters: String, title: String) throws -> ChangeSet {
        if host != nil { return try sendToHost(.createProject(letters: letters, title: title)) }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try requireWritable()
        guard FileShape.isProjectFolder(letters) else {
            throw MutationError.refused("a project ID is 1 to 3 capital letters: \(letters)")
        }
        if store.item(letters) != nil { throw MutationError.refused("there is already a project \(letters)") }
        let clean = try checkedTitle(title)
        for id in store.usedIDs where String(id.prefix { $0.isUppercase }) == letters {
            let source = store.retired.contains(id) ? "the retired list has" : "the store uses"
            throw MutationError.refused("\(letters) is taken: \(source) \(id)")
        }
        let rank = (store.projects.last?.rank ?? 0) + 10
        let item = Item(id: letters, title: clean, kind: .project, project: letters, rank: rank, reviewed: true)
        var set = try commit("project \(letters) created", [item], operation: "create_project")
        set.createdID = letters
        return set
    }

    /// Takes a change set back. The files must still be as the change left them.
    public mutating func undo(_ set: ChangeSet) throws {
        if host != nil {
            _ = try sendToHost(.undo(set))
            return
        }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try apply(set.inverse, logAs: "undo \(set.operation)")
    }

    public mutating func redo(_ set: ChangeSet) throws {
        if host != nil {
            _ = try sendToHost(.redo(set))
            return
        }
        let lock = try beginWrite()
        defer { endWrite(lock) }
        try apply(set, logAs: "redo \(set.operation)")
    }

    /// Does a request from another machine. A window there composed it against its copy, which is as
    /// old as its last fill: if a file it rests on is no longer what that window read, someone
    /// changed it since, and the request is refused with nothing written, as a window on this
    /// machine is refused when a file changed on disk under it.
    ///
    /// The comparison is made inside the write lock, against the files as they are then, and the
    /// operation runs under that same lock: nothing can change a file between the two. What this
    /// Mutator had loaded before does not enter into it, so one that lives as long as a connection
    /// judges every request by the plan as it is.
    public mutating func apply(_ request: PlanRequest, based: [String: String]) throws -> ChangeSet {
        let lock = try beginWrite(refresh: true)
        defer { endWrite(lock) }
        for (path, hash) in based.sorted(by: { $0.key < $1.key }) where read(path).map(sha256Hex) != hash {
            let name = request.subject.item ?? request.subject.note ?? path
            throw MutationError.refused("\(name) was changed on the plan's host after this window read it. Nothing was changed. The window now shows it as it is: look again.")
        }
        return try apply(request)
    }

    /// Serialize validation, staging, replacement and logging on this machine. Keep the loaded
    /// snapshot so existing stale-write checks still refuse an edit based on old data.
    private mutating func beginWrite(refresh: Bool = false) throws -> StoreWriteLock? {
        if writing { return nil }
        let lock = try StoreWriteLock(dir: dir, lockDirectory: lockDirectory)
        let current = try keeper?.load(dir) ?? Store.load(dir)
        if let reason = current.readOnlyReason { throw MutationError.refused(reason) }
        if refresh { store = current }
        writing = true
        return lock
    }

    private mutating func endWrite(_ lock: StoreWriteLock?) {
        if lock != nil { writing = false }
        withExtendedLifetime(lock) {}
    }

    // MARK: Validation

    /// The first check of every operation: nothing is written to a store that is not fully read.
    private func requireWritable() throws {
        if FileManager.default.fileExists(atPath: dir.appendingPathComponent(StoreMarker.readOnly).path) {
            throw MutationError.refused("this store is read-only (\(StoreMarker.readOnly)): edit a trial copy")
        }
        if let reason = store.readOnlyReason { throw MutationError.refused(reason) }
    }

    private func editable(_ id: String) throws -> Item {
        try requireWritable()
        guard let item = store.item(id) else { throw MutationError.refused("no item \(id)") }
        guard item.kind != .project else { throw MutationError.refused("\(id) is a project and is not edited") }
        return item
    }

    /// A relayed status change never settles what the owner holds: closing an item closes what it asks
    /// of the owner and clears the owner's report, and reopening one undoes a closing that may be theirs.
    private func checkRelayed(_ item: Item, closing: Bool) throws {
        try checkRelayedHolder(item)
        if !item.status.isOpen { throw MutationError.refused("\(item.id) is \(item.status.rawValue), and a relayed change does not reopen it") }
        if closing, !item.ownerAsks.isEmpty || item.hold != nil || item.ownerProblem != nil {
            throw MutationError.refused("\(item.id) waits on the owner, and a relayed change does not close it")
        }
    }

    private func checkRelayedHolder(_ item: Item) throws {
        if let holder = item.claimedBy, holder != actor {
            throw MutationError.refused("\(item.id) is claimed by \(holder), and a relayed change leaves that claim alone")
        }
    }

    private func requireOneLine(_ text: String, _ what: String) throws {
        if text.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) {
            throw MutationError.refused("\(what) must be one line")
        }
    }

    /// One line of text for a field that nil clears. Text that is empty is a refusal, not a clear.
    /// `text` as a paragraph of its own after `body`.
    private static func adding(_ text: String, to body: String) -> String {
        let lead = body.isEmpty ? "" : body.hasSuffix("\n") ? "\n" : "\n\n"
        return "\(body)\(lead)\(text)\n"
    }

    private func checkedAddition(_ addition: String) throws -> String {
        let text = addition.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { throw MutationError.refused("body+= needs its text") }
        return text
    }

    /// A packed child's text is its holder's, and a body of its own would cut it off from that text.
    private func checkOwnText(_ item: Item, _ field: String) throws {
        guard let holder = item.definedIn else { return }
        throw MutationError.refused("\(item.id)'s text is in \(holder), and \(field) would cut it off from that text. replace_body= gives it a body of its own on purpose.")
    }

    /// Refuses a new body that keeps under half of the old one's words. Words and not length, since a
    /// rewrite of the same length loses as much, and each use of a word counts, so a repeat cannot
    /// stand in for the rest. Over the plan's first 117 body edits this line stopped every wipe, which
    /// kept at most 12%, and let 107 edits through.
    private func checkKept(_ text: String, _ body: String, of owner: String) throws {
        let old = text.split(whereSeparator: \.isWhitespace)
        var left = Dictionary(body.split(whereSeparator: \.isWhitespace).map { ($0, 1) }, uniquingKeysWith: +)
        var kept = 0
        for word in old where left[word, default: 0] > 0 {
            left[word, default: 0] -= 1
            kept += 1
        }
        if kept * 2 < old.count {
            throw MutationError.refused("body= replaces all of \(owner)'s text and keeps \(kept * 100 / old.count)% of its words (\(text.count) to \(body.count) characters). body+= adds to it; replace_body= replaces it on purpose.")
        }
    }

    private func checkedText(_ text: String?, _ refusal: String) throws -> String? {
        guard let text else { return nil }
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty { throw MutationError.refused(refusal) }
        try requireOneLine(clean, "the text")
        return clean
    }

    private func checkedTitle(_ title: String) throws -> String {
        let clean = title.trimmingCharacters(in: .whitespaces)
        if clean.isEmpty { throw MutationError.refused("the title is empty") }
        try requireOneLine(clean, "the title")
        return clean
    }

    private func checkSize(_ size: String?) throws {
        guard let size else { return }
        guard Importer.isSize(size[...]) else { throw MutationError.refused("bad size \(size): use S, M, L, XL or a range such as M-L") }
    }

    private func checkWords(_ words: [String], _ key: String) throws {
        for word in words where word.isEmpty || word.contains(where: { ", []\n".contains($0) }) {
            throw MutationError.refused("bad \(key) entry: \(word)")
        }
    }

    // MARK: Rank

    private func insertionIndex(_ position: Position, id: String, siblings: [Item]) throws -> Int {
        func index(of target: String) throws -> Int {
            if target == id { throw MutationError.refused("\(id) cannot go next to itself") }
            guard let found = siblings.firstIndex(where: { $0.id == target }) else {
                throw MutationError.refused("\(target) is not a sibling there")
            }
            return found
        }
        switch position {
        case .before(let target): return try index(of: target)
        case .after(let target): return try index(of: target) + 1
        case .end: return siblings.count
        }
    }

    /// Gives the item a rank at `index`: the midpoint so one file changes, or 10, 20, 30 for the
    /// whole sibling group when there is no integer gap. Returns every item that changed.
    private func place(_ item: inout Item, at index: Int, among siblings: [Item]) -> [Item] {
        let lower = index > 0 ? siblings[index - 1].rank : 0
        guard index < siblings.count else {
            item.rank = lower + 10
            return [item]
        }
        let upper = siblings[index].rank
        if upper - lower >= 2 {
            item.rank = lower + (upper - lower) / 2
            return [item]
        }
        var changed: [Item] = []
        var ordered = siblings
        ordered.insert(item, at: index)
        for (n, sibling) in ordered.enumerated() {
            var next = sibling
            next.rank = (n + 1) * 10
            if next.id == item.id {
                item.rank = next.rank
                changed.append(next)
            } else if next.rank != sibling.rank {
                changed.append(next)
            }
        }
        return changed
    }

    /// `place` for the priority queue: the midpoint so one file changes, or 10, 20, 30 for the whole
    /// queue when there is no integer gap. Returns every item that changed.
    private func queuePlace(_ item: inout Item, at index: Int, among queue: [Item]) -> [Item] {
        let lower = index > 0 ? queue[index - 1].priority ?? 0 : 0
        guard index < queue.count else {
            item.priority = lower + 10
            return [item]
        }
        let upper = queue[index].priority ?? 0
        if upper - lower >= 2 {
            item.priority = lower + (upper - lower) / 2
            return [item]
        }
        var changed: [Item] = []
        var ordered = queue
        ordered.insert(item, at: index)
        for (n, queued) in ordered.enumerated() {
            var next = queued
            next.priority = (n + 1) * 10
            if next.id == item.id {
                item.priority = next.priority
                changed.append(next)
            } else if next.priority != queued.priority {
                changed.append(next)
            }
        }
        return changed
    }

    // MARK: Writing

    private mutating func commit(_ summary: String, _ updated: [Item], operation: String, logged: [FieldChange] = [],
                                 files: [FileChange] = []) throws -> ChangeSet {
        // Files that are not items (pictures) go first, so a picture is in place before a line names it.
        var changes: [FileChange] = files
        var removals: [FileChange] = []
        for item in updated {
            let old = store.item(item.id).map { store.path(of: $0) }
            let new = Store.path(id: item.id, project: item.project)
            let bytes = try rendered(item)
            if old == new || old == nil {
                let current = try checkedCurrent(old)
                if current != bytes { changes.append(FileChange(path: new, before: current, after: bytes)) }
            } else if let old {
                changes.append(FileChange(path: new, before: nil, after: bytes))
                removals.append(FileChange(path: old, before: try checkedCurrent(old), after: nil))
            }
        }
        let set = ChangeSet(summary: summary, changes: changes + removals, operation: operation, logged: logged)
        if !set.isEmpty { try apply(set, logAs: operation) }
        return set
    }

    private func rendered(_ item: Item) throws -> [UInt8] {
        do {
            return try item.rendered()
        } catch {
            throw MutationError.refused("\(error)")
        }
    }

    /// The file as it is now, which must be the file as it was loaded.
    private mutating func checkedCurrent(_ path: String?) throws -> [UInt8]? {
        guard let path else { return nil }
        let current = read(path)
        if current.map(sha256Hex) != store.fileHashes[path] { try stale(path) }
        return current
    }

    private func read(_ path: String) -> [UInt8]? {
        FileManager.default.contents(atPath: dir.appendingPathComponent(path).path).map { [UInt8]($0) }
    }

    private mutating func stale(_ path: String) throws -> Never {
        // Whole, and kept so: a file that was other than it was read is never taken again from what was kept.
        store = try keeper?.loadWhole(dir) ?? Store.load(dir)
        throw MutationError.changedOnDisk(path)
    }

    /// Check everything, stage everything, then swap the files in. A check-then-rename guard, not a
    /// lock. New files are created exclusively, so two writers cannot both take one ID.
    private mutating func apply(_ set: ChangeSet, logAs operation: String) throws {
        let fm = FileManager.default
        try requireWritable()
        for change in set.changes where read(change.path) != change.before { try stale(change.path) }

        var staged: [String: URL] = [:]
        defer { for url in staged.values { try? fm.removeItem(at: url) } }
        for change in set.changes {
            guard let after = change.after else { continue }
            let target = dir.appendingPathComponent(change.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
            try Data(after).write(to: temp)
            staged[change.path] = temp
        }

        var done: [FileChange] = []
        do {
            for change in set.changes {
                try swapIn(change, temp: staged[change.path])
                done.append(change)
            }
        } catch {
            for change in done.reversed() { restore(change) }
            try reload()
            throw error
        }
        try reload()
        writeLog(set, operation: operation)
    }

    /// After the files, because the files are the truth. A failure here does not undo the change.
    private mutating func writeLog(_ set: ChangeSet, operation: String, ids: [String]? = nil) {
        let fields = ChangeLog.fieldChanges(set)
        let entry = LogEntry(time: now(), actor: actor, op: operation, ids: ids ?? fields.ids, changes: fields.changes + set.logged)
        written.append(entry)
        // A sync client's copy of the log goes back into it before this line is written
        ChangeLog.foldConflictCopies(in: dir)
        do {
            try ChangeLog.append(entry, to: dir)
            logFailure = nil
        } catch {
            logFailure = "\(error)"
        }
    }

    private mutating func swapIn(_ change: FileChange, temp: URL?) throws {
        let target = dir.appendingPathComponent(change.path)
        if let temp, change.before == nil {
            try createExclusively(temp: temp, target: target, path: change.path, bytes: change.after ?? [])
        } else if let temp {
            if rename(temp.path, target.path) != 0 {
                throw MutationError.refused("cannot write \(change.path): \(String(cString: strerror(errno)))")
            }
        } else {
            try FileManager.default.removeItem(at: target)
        }
    }

    /// Atomic, and with no second name for the file, so a sync client never sees a hard link. A volume
    /// without exclusive rename says ENOTSUP: then the file is created exclusively and written in
    /// place, which keeps the promise that two writers cannot take one name and gives up atomic
    /// content, the right trade for a new file. Any other error is a refusal.
    private func createExclusively(temp: URL, target: URL, path: String, bytes: [UInt8]) throws {
        let failure = exclusiveRename(temp.path, target.path)
        if failure == 0 { return }
        if failure == EEXIST { throw MutationError.changedOnDisk(path) }
        guard failure == ENOTSUP else {
            throw MutationError.refused("cannot create \(path): \(String(cString: strerror(failure)))")
        }
        let file = open(target.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
        guard file >= 0 else {
            if errno == EEXIST { throw MutationError.changedOnDisk(path) }
            throw MutationError.refused("cannot create \(path): \(String(cString: strerror(errno)))")
        }
        defer { close(file) }
        let written = bytes.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
        if written != bytes.count {
            let reason = String(cString: strerror(errno))
            #if canImport(Darwin)
            Darwin.unlink(target.path)
            #else
            Glibc.unlink(target.path)
            #endif
            throw MutationError.refused("cannot write \(path): \(reason)")
        }
    }

    /// Puts one file back after a later file in the same change failed.
    private func restore(_ change: FileChange) {
        let target = dir.appendingPathComponent(change.path)
        if let before = change.before {
            try? Data(before).write(to: target, options: .atomic)
        } else {
            try? FileManager.default.removeItem(at: target)
        }
    }
}

/// Undo and redo over returned change sets. A failed undo stays on its stack, so it can be retried.
public struct EditHistory {
    public private(set) var undoStack: [ChangeSet] = []
    public private(set) var redoStack: [ChangeSet] = []

    public init() {}

    public var canUndo: Bool { !undoStack.isEmpty }
    public var canRedo: Bool { !redoStack.isEmpty }

    public mutating func record(_ set: ChangeSet) {
        guard !set.isEmpty else { return }
        undoStack.append(set)
        redoStack = []
    }

    public mutating func undo(with mutator: inout Mutator) throws {
        guard let set = undoStack.last else { return }
        try mutator.undo(set)
        undoStack.removeLast()
        redoStack.append(set)
    }

    public mutating func redo(with mutator: inout Mutator) throws {
        guard let set = redoStack.last else { return }
        try mutator.redo(set)
        redoStack.removeLast()
        undoStack.append(set)
    }
}
