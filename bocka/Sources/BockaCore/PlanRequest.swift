import Foundation

/// One operation of the mutation layer with its arguments: what a window on a copy sends to the
/// plan's host in place of writing. The host's Mutator does it under the host's lock, with every
/// check it has, and answers with the change set, which is also how the window takes it back.
public enum PlanRequest: Codable, Equatable, Sendable {
    case setStatus(id: String, status: ItemStatus, note: String?, evidence: [String]?)
    case reorder(id: String, position: Position)
    case move(id: String, parent: String, position: Position)
    case create(parent: String, title: String, size: String?)
    case edit(id: String, edit: ItemEdit)
    case editNote(name: String, edit: NoteEdit)
    case retireNote(name: String)
    case link(id: String, type: LinkType, target: String)
    case unlink(id: String, type: LinkType, target: String)
    case setPriority(id: String, place: QueuePlace?)
    case setReviewed(id: String, reviewed: Bool)
    case setHold(id: String, reason: String?, until: String?)
    case setOwnerDecision(id: String, question: String?, options: [OwnerOption])
    case setOwnerOptions(id: String, options: [OwnerOption])
    case discuss(id: String, comment: String?)
    case answerDecision(id: String, answer: String)
    case attachPicture(id: String, bytes: Data, caption: String)
    case setOwnerAction(id: String, action: String?)
    case confirmAction(id: String)
    case reportProblem(id: String, comment: String?)
    case claim(id: String, name: String, ttl: String?, place: ClaimPlace?)
    case release(id: String)
    case createProject(letters: String, title: String)
    case undo(ChangeSet)
    case redo(ChangeSet)
}

/// Where a Mutator on a copy sends its operations: the plan's host, however it is reached.
public protocol PlanRequestSender: AnyObject, Sendable {
    /// Has the host do the operation and brings this machine's copy up to it. `based` is what the
    /// operation was composed against: the sha256 of each file it rests on, as this side read it.
    /// Throws the host's own refusal, word for word, or that the host cannot be reached; then
    /// nothing has changed on the host.
    func send(_ request: PlanRequest, based: [String: String]) throws -> ChangeSet
}

extension PlanRequest {
    /// The item an operation is about, or the note: the file the person was looking at when they
    /// made it. A new item or project has none, and undo and redo carry the files' own bytes.
    var subject: (item: String?, note: String?) {
        switch self {
        case .setStatus(let id, _, _, _), .reorder(let id, _), .move(let id, _, _), .edit(let id, _), .link(let id, _, _),
             .unlink(let id, _, _), .setPriority(let id, _), .setReviewed(let id, _), .setHold(let id, _, _),
             .setOwnerDecision(let id, _, _), .setOwnerOptions(let id, _), .discuss(let id, _), .answerDecision(let id, _),
             .attachPicture(let id, _, _), .setOwnerAction(let id, _), .confirmAction(let id), .reportProblem(let id, _),
             .claim(let id, _, _, _), .release(let id):
            return (id, nil)
        case .editNote(let name, _), .retireNote(let name):
            return (nil, name)
        case .create, .createProject, .undo, .redo:
            return (nil, nil)
        }
    }
}

extension Mutator {
    /// What a request from this side rests on: its item's file, or its note's, with the sha256 this
    /// side read. The host holds its own file against it.
    func basis(of request: PlanRequest) -> [String: String] {
        let subject = request.subject
        let path = subject.item.flatMap { store.item($0) }.map { store.path(of: $0) } ?? subject.note.map { "notes/\($0).md" }
        guard let path, let hash = store.fileHashes[path] else { return [:] }
        return [path: hash]
    }

    /// Does a request, on the machine that holds the plan. Undo and redo answer with the set they were given.
    public mutating func apply(_ request: PlanRequest) throws -> ChangeSet {
        switch request {
        case .setStatus(let id, let status, let note, let evidence): return try setStatus(id, status, note: note, evidence: evidence)
        case .reorder(let id, let position): return try reorder(id, position)
        case .move(let id, let parent, let position): return try move(id, parent: parent, position)
        case .create(let parent, let title, let size): return try create(parent: parent, title: title, size: size)
        case .edit(let id, let edit): return try self.edit(id, edit)
        case .editNote(let name, let edit): return try editNote(name, edit)
        case .retireNote(let name): return try retireNote(name)
        case .link(let id, let type, let target): return try link(id, type, target)
        case .unlink(let id, let type, let target): return try unlink(id, type, target)
        case .setPriority(let id, let place): return try setPriority(id, place)
        case .setReviewed(let id, let reviewed): return try setReviewed(id, reviewed)
        case .setHold(let id, let reason, let until): return try setHold(id, reason, until: until)
        case .setOwnerDecision(let id, let question, let options): return try setOwnerDecision(id, question, options: options)
        case .setOwnerOptions(let id, let options): return try setOwnerOptions(id, options)
        case .discuss(let id, let comment): return try discuss(id, comment: comment)
        case .answerDecision(let id, let answer): return try answerDecision(id, answer)
        case .attachPicture(let id, let bytes, let caption): return try attachPicture(id, bytes: [UInt8](bytes), caption: caption)
        case .setOwnerAction(let id, let action): return try setOwnerAction(id, action)
        case .confirmAction(let id): return try confirmAction(id)
        case .reportProblem(let id, let comment): return try reportProblem(id, comment: comment)
        case .claim(let id, let name, let ttl, let place): return try claim(id, as: name, ttl: ttl, place: place)
        case .release(let id): return try release(id)
        case .createProject(let letters, let title): return try createProject(letters, title: title)
        case .undo(let set):
            try requirePlanPaths(set)
            try undo(set)
            return set
        case .redo(let set):
            try requirePlanPaths(set)
            try redo(set)
            return set
        }
    }

    /// A change set from another machine names files. Only files of a plan are written for it.
    private func requirePlanPaths(_ set: ChangeSet) throws {
        for change in set.changes where !PlanSnapshot.isPlanPath(change.path) {
            throw MutationError.refused("\(change.path) is no file of a plan")
        }
    }
}

extension ItemEdit {
    /// `size` has three states: leave it, set it, clear it. JSON has two for a key, so the clearing is its own word.
    private enum Key: String, CodingKey {
        case title, size, clearSize, body, bodyAddition, keepsBody, runsOn, repos, reviewed, markers, evidence, holdUntil, verified, verifyEvery
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        self.init(title: try c.decodeIfPresent(String.self, forKey: .title),
                  size: try c.decodeIfPresent(Bool.self, forKey: .clearSize) == true ? .some(nil) : try c.decodeIfPresent(String.self, forKey: .size).map { .some($0) },
                  body: try c.decodeIfPresent(String.self, forKey: .body),
                  bodyAddition: try c.decodeIfPresent(String.self, forKey: .bodyAddition),
                  keepsBody: try c.decodeIfPresent(Bool.self, forKey: .keepsBody) ?? false,
                  runsOn: try c.decodeIfPresent([String].self, forKey: .runsOn),
                  repos: try c.decodeIfPresent([String].self, forKey: .repos),
                  reviewed: try c.decodeIfPresent(Bool.self, forKey: .reviewed),
                  markers: try c.decodeIfPresent([String].self, forKey: .markers),
                  evidence: try c.decodeIfPresent([String].self, forKey: .evidence),
                  holdUntil: try c.decodeIfPresent(String.self, forKey: .holdUntil),
                  verified: try c.decodeIfPresent(String.self, forKey: .verified),
                  verifyEvery: try c.decodeIfPresent(String.self, forKey: .verifyEvery))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encodeIfPresent(title, forKey: .title)
        if let size {
            if let size { try c.encode(size, forKey: .size) } else { try c.encode(true, forKey: .clearSize) }
        }
        try c.encodeIfPresent(body, forKey: .body)
        try c.encodeIfPresent(bodyAddition, forKey: .bodyAddition)
        try c.encode(keepsBody, forKey: .keepsBody)
        try c.encodeIfPresent(runsOn, forKey: .runsOn)
        try c.encodeIfPresent(repos, forKey: .repos)
        try c.encodeIfPresent(reviewed, forKey: .reviewed)
        try c.encodeIfPresent(markers, forKey: .markers)
        try c.encodeIfPresent(evidence, forKey: .evidence)
        try c.encodeIfPresent(holdUntil, forKey: .holdUntil)
        try c.encodeIfPresent(verified, forKey: .verified)
        try c.encodeIfPresent(verifyEvery, forKey: .verifyEvery)
    }
}

extension FileChange {
    /// A file's bytes as base64, not as a list of numbers, which is four times as long.
    private enum Key: String, CodingKey { case path, before, after }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Key.self)
        self.init(path: try c.decode(String.self, forKey: .path),
                  before: try c.decodeIfPresent(Data.self, forKey: .before).map { [UInt8]($0) },
                  after: try c.decodeIfPresent(Data.self, forKey: .after).map { [UInt8]($0) })
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Key.self)
        try c.encode(path, forKey: .path)
        try c.encodeIfPresent(before.map { Data($0) }, forKey: .before)
        try c.encodeIfPresent(after.map { Data($0) }, forKey: .after)
    }
}
