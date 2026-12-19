#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// What a host app shows of one plan item it links to, a pane started for the item or a row of its activity: the
/// display fields as the plan holds them, and nothing else of the item, its files or the plan.
public struct LinkedItem: Sendable, Equatable {
    /// Who holds the item, and the day they claimed it, as the plan says.
    public struct Claim: Sendable, Equatable {
        public let by: String
        public let on: String?
    }

    /// What the item asks of the owner: a decision with its options, something to discuss, to do, or a problem.
    public struct Question: Sendable, Equatable {
        public let decision: String?
        public let options: [OwnerOption]
        public let discuss, action, problem: String?
    }

    public let id, title: String
    public let status: ItemStatus
    public let statusNote, closed, hold: String?
    public let claim: Claim?
    /// The evidence words as they were given (`pr:42`, `commit:abc1234`, `test:x`, `file:y`, `none`): what was said,
    /// not checked here.
    public let evidence: [String]
    /// Nil when the item asks nothing of the owner.
    public let question: Question?

    public init(_ item: Item) {
        id = item.id
        title = item.title
        status = item.status
        statusNote = item.statusNote
        closed = item.closed
        hold = item.hold
        claim = item.claimedBy.map { Claim(by: $0, on: item.claimed) }
        evidence = item.evidence
        let asked = item.ownerDecision != nil || !item.ownerOptions.isEmpty || item.ownerDiscuss != nil
            || item.ownerAction != nil || item.ownerProblem != nil
        question = asked ? Question(decision: item.ownerDecision, options: item.ownerOptions, discuss: item.ownerDiscuss,
                                    action: item.ownerAction, problem: item.ownerProblem) : nil
    }
}

/// Where a linked item was read from.
public enum LinkedItemSource: Sendable, Equatable {
    /// A plan folder on this machine.
    case plan
    /// This machine's copy of a plan on another machine. `asOf`: when the copy was last known to be as the host has
    /// it; `hostAway`: the window's last question to the host was not answered. Nil where that is not known without
    /// reading.
    case copy(asOf: String?, hostAway: Bool?)
}

/// What became of looking up a linked item.
public enum LinkedItemLookup: Sendable, Equatable {
    case item(LinkedItem, LinkedItemSource)
    /// Archived: the plan's retired list has it.
    case retired
    /// The plan was read whole and has no item with that id.
    case missing
    /// Nothing can be said: why, in words.
    case unavailable(String)

    /// The item in a plan that is in memory already. A plan that did not load whole cannot say that an item is not
    /// in it.
    public static func find(_ id: String, in store: Store, source: LinkedItemSource) -> LinkedItemLookup {
        if let item = store.item(id) { return .item(LinkedItem(item), source) }
        if store.retired.files[id] != nil { return .retired }
        if !store.loadErrors.isEmpty || !store.notLocal.isEmpty {
            return .unavailable("the plan did not load whole, so it cannot say whether it has \(id)")
        }
        return .missing
    }

    /// The item in a plan that no window has open, read once. Blocking: call it off the main thread.
    ///
    /// A folder on this machine is read as it is. For a plan on another machine only this machine's copy of it is
    /// read, when there is one: the host is never asked. Nothing is fetched, written or made, and a file still in the
    /// cloud is not brought down. A plan on a network mount, a copy that is not whole (a fill that is under way or
    /// stopped half way), or a plan that did not load whole gives `unavailable`.
    public static func read(store address: String, id: String, cache: URL? = nil,
                            environment: [String: String] = ProcessInfo.processInfo.environment) -> LinkedItemLookup {
        read(store: address, id: id, cache: cache, environment: environment, files: SystemFileAvailability())
    }

    /// `files` says which files are on this machine; whatever it is, none is ever asked to come down.
    static func read(store address: String, id: String, cache: URL?, environment: [String: String],
                     files: FileAvailability) -> LinkedItemLookup {
        let local = NoDownload(inner: files)
        if RemotePlan.isRemote(address) {
            return readCopy(address, id: id, cache: cache ?? RemoteCall.cacheFolder(environment: environment), files: local)
        }
        guard address.hasPrefix("/") else { return .unavailable("\(address) is no plan address") }
        do {
            let store = try Store.load(URL(fileURLWithPath: address, isDirectory: true), availability: local, wait: 0)
            return find(id, in: store, source: .plan)
        } catch {
            return .unavailable("\(error)")
        }
    }

    private static func readCopy(_ address: String, id: String, cache: URL, files: NoDownload) -> LinkedItemLookup {
        let plan: RemotePlan
        do { plan = try RemotePlan(address) } catch { return .unavailable("\(error)") }
        let copy = PlanCopy(dir: PlanCopy.folder(for: plan, cache: cache))
        var info = stat()
        guard lstat(copy.dir.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
            return .unavailable("this machine has no copy of \(plan.text)")
        }
        let manifestURL = copy.dir.appendingPathComponent(PlanCopy.manifestFile)
        guard let state = copy.state, let held = try? RemotePlan(state.address), held.same(as: plan),
              let data = FileManager.default.contents(atPath: manifestURL.path),
              let manifest = try? JSONDecoder().decode(PlanManifest.self, from: data), manifest.token == state.token else {
            return .unavailable("the copy of \(plan.text) has never been filled whole")
        }
        let store: Store
        do {
            store = try Store.load(copy.dir, availability: files, wait: 0)
        } catch {
            return .unavailable("\(error)")
        }
        // What was read has to be what the last whole fill wrote, file for file: a fill under way changes files
        // before it writes its manifest.
        // A copy that Bocka sets aside when it reads the plan (a conflict copy) is read by no one, here either.
        let aside = Set(store.conflictCopies)
        let vouched = Dictionary(manifest.files.filter { Self.isLoaded($0.path) && !aside.contains($0.path) }.map { ($0.path, $0.sha256) },
                                 uniquingKeysWith: { first, _ in first })
        guard store.loadErrors.isEmpty, store.notLocal.isEmpty, store.fileHashes == vouched else {
            return .unavailable("the copy of \(plan.text) is not whole: a fill may be under way")
        }
        return find(id, in: store, source: .copy(asOf: state.asOf, hostAway: nil))
    }

    /// The files a load reads and hashes: the items, the notes and the retired list.
    private static func isLoaded(_ path: String) -> Bool {
        if path == RetiredIDs.fileName { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last, last.hasSuffix(".md"), !last.hasPrefix(".") else { return false }
        let stem = String(last.dropLast(3))
        switch parts.count {
        case 3: return parts[0] == "items" && FileShape.isProjectFolder(parts[1]) && FileShape.isItemStem(stem)
        case 2: return parts[0] == "notes" && FileShape.isNoteStem(stem)
        default: return false
        }
    }
}

extension RemotePlan {
    /// The same plan: who logs in where, and the folder there. How the host's bocka is reached is no part of it.
    func same(as other: RemotePlan) -> Bool {
        destination == other.destination && (port ?? 22) == (other.port ?? 22) && path == other.path
    }
}

/// Files are read only when they are on this machine already: none is asked of a cloud provider.
struct NoDownload: FileAvailability {
    let inner: FileAvailability
    func isLocal(_ url: URL) -> Bool { inner.isLocal(url) }
    func isLocal(path: String, given info: stat?) -> Bool { inner.isLocal(path: path, given: info) }
    func requestDownload(_ url: URL) throws {}
}
