#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import Foundation

public func sha256Hex(_ bytes: [UInt8]) -> String {
    // Lower-case hex, written out directly: formatting each byte took more time than reading the plan.
    let digits = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(64)
    for byte in SHA256.hash(data: bytes) {
        out.append(digits[Int(byte >> 4)])
        out.append(digits[Int(byte & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

/// IDs the archive names and the plan no longer defines, each with the files that name it.
public struct RetiredIDs: Equatable, Sendable {
    public static let fileName = "retired-ids.txt"

    public var files: [String: [String]] = [:]

    public init(files: [String: [String]] = [:]) {
        self.files = files
    }

    public init(parsing text: String) throws {
        for line in text.split(separator: "\n") {
            guard let colon = line.range(of: ": ") else { throw FrontMatterError("bad line in \(Self.fileName): \(line)") }
            files[String(line[..<colon.lowerBound])] = line[colon.upperBound...].components(separatedBy: ", ")
        }
    }

    public func contains(_ id: String) -> Bool { files[id] != nil }

    public func rendered() -> String {
        files.keys.sorted().map { "\($0): \(files[$0]!.joined(separator: ", "))\n" }.joined()
    }
}

/// Marker files. READONLY is written by an import and refuses every write. TRIAL only drives the
/// banner. A store with neither is an ordinary writable store.
public enum StoreMarker {
    public static let readOnly = "READONLY"
    public static let trial = "TRIAL"
}

/// A store directory read from disk: `items/<PROJECT>/<ID>.md` and `notes/<nn>-<slug>.md`.
public struct Store {
    public struct File: Equatable {
        public var folder: String
        public var stem: String
        public var id: String
    }

    public var items: [Item] = []
    public var notes: [Note] = []
    public var files: [File] = []
    /// Files that could not be read as items or notes.
    public var loadErrors: [String] = []
    /// Files still in the cloud when the load gave up waiting for them, by path relative to the store.
    /// They were not read: reading one would block until the cloud provider delivered it.
    public var notLocal: [String] = []
    /// How long the load waited for them, for the message.
    public var notLocalWait: TimeInterval = 0
    public var retired = RetiredIDs()
    public var isReadOnly = false
    public var isTrial = false
    /// From the `bocka-store` marker; the folder's own name on a store from before markers.
    public var name = ""
    /// Files a sync client left beside the real ones, by path relative to the store. Never loaded.
    public var conflictCopies: [String] = []
    /// Our own temp files, left by a crash. Never loaded.
    public var leftoverTemp: [String] = []
    /// When each of them was last written, for saying how old it is.
    public var leftoverTempWritten: [String: Date] = [:]
    /// Each item's picture folder (`items/<PROJECT>/<ID>`) with the names in it, listed and never
    /// read, so a picture still in the cloud stays there. Dot files and the removed folder are left out.
    public var pictureFolders: [String: [String]] = [:]
    /// The content hash of every item file as loaded, by path relative to the store. The stale-write guard.
    public var fileHashes: [String: String] = [:]
    /// What this read kept for the next (`ReadKeeper`), and whether it differs from what the read was given.
    public internal(set) var kept = KeptRead()
    public internal(set) var keptChanged = false

    private var byID: [String: Item] = [:]
    private var childrenByParent: [String: [Item]] = [:]
    private var conflictPartners: [String: [String]] = [:]
    private var blocksIndex: [String: [String]] = [:]
    private var pathByID: [String: String] = [:]

    public init(items: [Item] = [], notes: [Note] = [], retired: RetiredIDs = RetiredIDs()) {
        self.items = items
        self.notes = notes
        self.retired = retired
        index()
    }

    /// `kept` is what an earlier read of this plan kept (`ReadKeeper`): a file that is still the same file is
    /// taken from it and not read. Nil reads every file. `began` is when the read began, for a test.
    public static func load(_ dir: URL, availability: FileAvailability = SystemFileAvailability(),
                            wait: TimeInterval = LocalFiles.defaultWait,
                            networkKind: (URL) -> String? = NetworkMount.kind(of:),
                            kept previous: KeptRead? = nil, began: Int64 = KeptRead.now()) throws -> Store {
        var store = Store()
        let fm = FileManager.default
        // Before a file of it is read: a plan folder on another machine's file system is not opened.
        if let kind = networkKind(dir) { throw StoreError(NetworkMount.refusal(dir, kind: kind)) }
        let itemsDir = dir.appendingPathComponent("items")
        guard fm.fileExists(atPath: itemsDir.path) else {
            throw StoreError("\(dir.path) is not a plan folder: it has no items folder")
        }
        // The item files are listed first and looked at once each: one stat says whether a name is a
        // picture folder, whether the file is still in the cloud, and whether it is the file an earlier
        // read kept. Nothing is read yet.
        struct Listed {
            var folder: String
            var name: String
            var path: String
            var info: stat?
        }
        var listed: [Listed] = []
        var inTheCloud: [URL] = []
        let itemsPath = itemsDir.path
        for folder in try fm.contentsOfDirectory(atPath: itemsPath).sorted() where !folder.hasPrefix(".") {
            guard FileShape.isProjectFolder(folder) else {
                store.conflictCopies.append("items/\(folder)")
                continue
            }
            let folderPath = itemsPath + "/" + folder
            for name in try fm.contentsOfDirectory(atPath: folderPath).sorted() {
                let path = folderPath + "/" + name
                var info = stat()
                let found = stat(path, &info) == 0
                if !name.hasPrefix("."), FileShape.isItemStem(name), found, info.st_mode & S_IFMT == S_IFDIR {
                    let inside = (try? fm.contentsOfDirectory(atPath: path)) ?? []
                    store.pictureFolders["items/\(folder)/\(name)"] = inside.filter { !$0.hasPrefix(".") && $0 != Pictures.removedFolder }.sorted()
                    continue
                }
                guard store.keep(name, in: "items/\(folder)", suffix: ".md", shape: FileShape.isItemStem) else { continue }
                let one = Listed(folder: folder, name: name, path: path, info: found ? info : nil)
                if !availability.isLocal(path: path, given: one.info) { inTheCloud.append(URL(fileURLWithPath: path)) }
                listed.append(one)
            }
        }
        // Listing a folder never waits on the cloud; reading a placeholder does. Bring every file
        // this load reads (or a later write appends to) to this machine first, and skip the ones
        // that do not arrive in time.
        let missing = LocalFiles.ensure(storeFiles(dir, items: false) + inTheCloud, availability: availability, wait: wait)
        let missingPaths = Set(missing.map(\.path))
        store.notLocalWait = wait
        func local(_ url: URL, _ relative: String) -> Bool {
            guard missing.contains(url) else { return true }
            store.notLocal.append(relative)
            return false
        }
        let markerURL = dir.appendingPathComponent(StoreMarkerFile.fileName)
        var marker: StoreMarkerFile?
        if local(markerURL, StoreMarkerFile.fileName) { marker = try StoreFolder.readMarker(dir) }
        store.name = marker?.name ?? dir.lastPathComponent
        let folderSignature = KeptRead.signature(of: dir.path)
        var next = KeptRead(plan: dir.path, folder: folderSignature)
        let given = previous.flatMap { $0.isOf(dir.path, folder: folderSignature) ? $0 : nil }
        var readAgain = 0
        /// The file's entry from the last read when the file is still the one it was read from, with what it
        /// was read as; nil when it is to be read.
        func taken(_ path: String, _ relative: String, seen: stat?, _ make: ([UInt8]) throws -> Void) -> Bool {
            guard let entry = given?.entries[relative],
                  let now = seen.map(KeptRead.Signature.init) ?? KeptRead.signature(of: path), now == entry.signature else { return false }
            if !now.isRecent(began) { next.entries[relative] = entry }
            do {
                try make(entry.bytes)
            } catch {
                // what was kept does not read: the file is read as if nothing had been kept
                next.entries[relative] = nil
                return false
            }
            return true
        }
        /// Reads the file and keeps it for the next read unless it was written just now.
        func fresh(_ path: String, _ relative: String) throws -> [UInt8] {
            readAgain += 1
            let (bytes, signature) = try KeptRead.read(path)
            if let signature, !signature.isRecent(began) {
                next.entries[relative] = KeptRead.Entry(signature: signature, bytes: bytes, hash: sha256Hex(bytes))
            }
            return bytes
        }
        for one in listed {
            do {
                let (folder, path) = (one.folder, one.path)
                let stem = String(one.name.dropLast(3))
                let relative = "items/\(folder)/\(one.name)"
                if missingPaths.contains(path) {
                    store.notLocal.append(relative)
                    continue
                }
                func use(_ bytes: [UInt8], hash: String) throws {
                    let item: Item
                    if let known = given?.entries[relative]?.item, given?.entries[relative]?.hash == hash {
                        item = known
                    } else {
                        let parsed = try FrontMatter.parse(bytes)
                        item = try Item(fields: parsed.fields, body: parsed.body)
                    }
                    store.items.append(item)
                    store.files.append(File(folder: folder, stem: stem, id: item.id))
                    store.fileHashes[relative] = hash
                    next.entries[relative]?.item = item
                }
                // a file that came from the cloud just now was looked at before it came: looked at again
                let seen = inTheCloud.isEmpty ? one.info : nil
                if taken(path, relative, seen: seen, { try use($0, hash: given!.entries[relative]!.hash) }) { continue }
                do {
                    let bytes = try fresh(path, relative)
                    try use(bytes, hash: next.entries[relative]?.hash ?? sha256Hex(bytes))
                } catch {
                    next.entries[relative] = nil
                    store.loadErrors.append("\(relative): \(error)")
                }
            }
        }
        store.dropCopiesByContent()
        let notesDir = dir.appendingPathComponent("notes")
        if fm.fileExists(atPath: notesDir.path) {
            for name in try fm.contentsOfDirectory(atPath: notesDir.path).sorted() {
                guard store.keep(name, in: "notes", suffix: ".md", shape: FileShape.isNoteStem) else { continue }
                let relative = "notes/\(name)"
                guard local(notesDir.appendingPathComponent(name), relative) else { continue }
                let path = notesDir.path + "/" + name
                func use(_ bytes: [UInt8], hash: String) throws {
                    let note: Note
                    if let known = given?.entries[relative]?.note, given?.entries[relative]?.hash == hash {
                        note = known
                    } else {
                        let parsed = try FrontMatter.parse(bytes)
                        note = try Note(name: String(name.dropLast(3)), fields: parsed.fields, body: parsed.body)
                    }
                    store.notes.append(note)
                    store.fileHashes[relative] = hash
                    next.entries[relative]?.note = note
                }
                if taken(path, relative, seen: nil, { try use($0, hash: given!.entries[relative]!.hash) }) { continue }
                do {
                    let bytes = try fresh(path, relative)
                    try use(bytes, hash: next.entries[relative]?.hash ?? sha256Hex(bytes))
                } catch {
                    next.entries[relative] = nil
                    store.loadErrors.append("\(relative): \(error)")
                }
            }
        }
        let logDir = dir.appendingPathComponent(ChangeLog.folder)
        for name in ((try? fm.contentsOfDirectory(atPath: logDir.path)) ?? []).sorted() {
            if store.keep(name, in: ChangeLog.folder, suffix: ".jsonl", shape: FileShape.isLogStem) {
                _ = local(logDir.appendingPathComponent(name), "\(ChangeLog.folder)/\(name)")
            }
        }
        for name in try fm.contentsOfDirectory(atPath: dir.path).sorted() {
            let copies = [StoreMarkerFile.fileName, "retired-ids", StoreMarker.readOnly, StoreMarker.trial]
            let isReal = name == StoreMarkerFile.fileName || name == RetiredIDs.fileName || name == StoreMarker.readOnly || name == StoreMarker.trial
            if !isReal, copies.contains(where: { name.hasPrefix($0) }) { store.conflictCopies.append(name) }
        }
        let retiredURL = dir.appendingPathComponent(RetiredIDs.fileName)
        if local(retiredURL, RetiredIDs.fileName), let data = fm.contents(atPath: retiredURL.path) {
            // hashed like an item, so a write to the list (revive) is checked against what was read
            store.fileHashes[RetiredIDs.fileName] = sha256Hex([UInt8](data))
            do {
                store.retired = try RetiredIDs(parsing: String(decoding: data, as: UTF8.self))
            } catch {
                store.loadErrors.append("\(error)")
            }
        }
        store.keptChanged = readAgain > 0 || next.entries.count != (given?.entries.count ?? -1)
        store.kept = next
        store.isReadOnly = fm.fileExists(atPath: dir.appendingPathComponent(StoreMarker.readOnly).path)
        store.isTrial = fm.fileExists(atPath: dir.appendingPathComponent(StoreMarker.trial).path)
        store.index()
        for path in store.leftoverTemp {
            store.leftoverTempWritten[path] = (try? fm.attributesOfItem(atPath: dir.appendingPathComponent(path).path))?[.modificationDate] as? Date
        }
        return store
    }

    /// Whether a directory entry is ours to read. Dot files are skipped, and anything else with the
    /// right ending but the wrong shape is a copy a sync client left, which is noted and not read.
    private mutating func keep(_ name: String, in folder: String, suffix: String, shape: (String) -> Bool) -> Bool {
        if name.hasPrefix(".") {
            if name.hasSuffix(".tmp") { leftoverTemp.append("\(folder)/\(name)") }
            return false
        }
        guard name.hasSuffix(suffix) else {
            if name.lowercased().contains("conflict") { conflictCopies.append("\(folder)/\(name)") }
            return false
        }
        guard shape(String(name.dropLast(suffix.count))) else {
            conflictCopies.append("\(folder)/\(name)")
            return false
        }
        return true
    }

    /// A file that says it is another item, while that item's own file exists, is a copy whatever
    /// its name looks like. Without the second file it stays, and check reports the mismatch.
    private mutating func dropCopiesByContent() {
        let stems = Set(files.map(\.stem))
        let copies = files.filter { $0.stem != $0.id && stems.contains($0.id) }
        for copy in copies {
            let path = "items/\(copy.folder)/\(copy.stem).md"
            conflictCopies.append(path)
            fileHashes[path] = nil
            if let index = files.firstIndex(of: copy) {
                files.remove(at: index)
                items.remove(at: index)
            }
        }
    }

    private mutating func index() {
        byID = [:]
        childrenByParent = [:]
        conflictPartners = [:]
        blocksIndex = [:]
        pathByID = [:]
        for file in files { pathByID[file.id] = "items/\(file.folder)/\(file.stem).md" }
        for item in items {
            for target in item.blockedBy { blocksIndex[target, default: []].append(item.id) }
            if byID[item.id] == nil { byID[item.id] = item }
            if let parent = item.parent { childrenByParent[parent, default: []].append(item) }
            if let other = item.conflictsWith {
                conflictPartners[item.id, default: []].append(other)
                conflictPartners[other, default: []].append(item.id)
            }
        }
        for key in childrenByParent.keys {
            childrenByParent[key]?.sort { ($0.rank, $0.id) < ($1.rank, $1.id) }
        }
    }

    public func item(_ id: String) -> Item? { byID[id] }

    /// Why nothing may be written. A file that did not load is an item this store cannot see, so a
    /// new ID could repeat it and a good link would read as dangling. Nil when every file loaded.
    public var readOnlyReason: String? {
        if let first = notLocal.first {
            let count = notLocal.count == 1 ? "1 file is" : "\(notLocal.count) files are"
            return "read-only, \(count) still in the cloud and not on this machine (\(first)): "
                + "the cloud provider did not deliver them within \(Int(notLocalWait)) s. Is its app (OneDrive) running?"
        }
        return loadErrors.first.map { "read-only, a file did not load: \($0)" }
    }

    /// Every file a load reads or a write appends to: the marker, the retired IDs, items, notes and logs.
    /// Only folder listings, which never wait on a cloud provider.
    static func storeFiles(_ dir: URL, items: Bool = true) -> [URL] {
        let fm = FileManager.default
        var urls = [dir.appendingPathComponent(StoreMarkerFile.fileName), dir.appendingPathComponent(RetiredIDs.fileName)]
            .filter { fm.fileExists(atPath: $0.path) }
        func files(in folder: URL, suffix: String) -> [URL] {
            ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
                .filter { !$0.hasPrefix(".") && $0.hasSuffix(suffix) }
                .map { folder.appendingPathComponent($0) }
        }
        let itemsDir = dir.appendingPathComponent("items")
        for folder in ((try? fm.contentsOfDirectory(atPath: itemsDir.path)) ?? []).sorted() where items && !folder.hasPrefix(".") {
            urls += files(in: itemsDir.appendingPathComponent(folder), suffix: ".md")
        }
        urls += files(in: dir.appendingPathComponent("notes"), suffix: ".md")
        urls += files(in: dir.appendingPathComponent(ChangeLog.folder), suffix: ".jsonl")
        return urls
    }

    /// The projects are data: the items of kind project, in rank order.
    public var projects: [Item] {
        items.filter { $0.kind == .project }.sorted { ($0.rank, $0.id) < ($1.rank, $1.id) }
    }

    public func children(of id: String) -> [Item] { childrenByParent[id] ?? [] }

    /// The other members of a conflict pair, on both the holder of the ID and the provisional key.
    public func conflicts(of id: String) -> [String] { conflictPartners[id] ?? [] }

    /// Where an item lives relative to the store. Its home project folder when it has no file yet.
    public func path(of item: Item) -> String {
        pathByID[item.id] ?? Store.path(id: item.id, project: item.project)
    }

    public static func path(id: String, project: String) -> String { "items/\(project)/\(id).md" }

    /// The reverse of blocked_by. Never stored.
    public func blocks(_ id: String) -> [String] { (blocksIndex[id] ?? []).sorted() }

    /// An item and everything under it, the item first.
    public func subtree(of id: String) -> [Item] {
        guard let root = byID[id] else { return [] }
        var found = [root]
        var seen: Set<String> = [id]
        // The result is also the queue. Removing its first element for
        // every visit would shift thousands of items on wide projects.
        var index = 0
        while index < found.count {
            for child in children(of: found[index].id) where seen.insert(child.id).inserted {
                found.append(child)
            }
            index += 1
        }
        return found
    }

    /// Why a move under `parent` is not allowed, or nil. Shared by the move itself and the drop preview.
    public func moveRefusal(_ id: String, parent: String) -> String? {
        guard let moving = item(id) else { return "no item \(id)" }
        guard let target = item(parent) else { return "no item \(parent)" }
        if parent == id || ancestors(of: parent).contains(id) { return "\(parent) is inside \(id)" }
        if !KindRules.allows(moving.kind, under: target.kind) {
            return "\(moving.kind == .assignment ? "an" : "a") \(moving.kind.rawValue) cannot go under the \(target.kind.rawValue) \(parent)"
        }
        return nil
    }

    /// What the outline lists under a parent. A closed item stays while something open is under it,
    /// so the open child can still be reached.
    public func outlineChildren(of parent: String, showClosed: Bool) -> [Item] {
        let all = children(of: parent)
        guard !showClosed else { return all }
        return all.filter { item in subtree(of: item.id).contains { $0.status.isOpen } }
    }

    /// What the completed mirror lists under a parent, the inverse of `outlineChildren`. An
    /// item shows when something closed is in its subtree, itself included, so an open item stays
    /// as the path to a closed one below it.
    public func completedChildren(of parent: String) -> [Item] {
        children(of: parent).filter { item in subtree(of: item.id).contains { !$0.status.isOpen } }
    }

    /// The items of a project that are done: the completed mirror's count. Declined, deferred and
    /// killed items are in the mirror too, by their status, and not counted as done.
    public func doneCount(project: String) -> Int {
        items.filter { $0.project == project && $0.kind != .project && $0.status == .done }.count
    }

    /// Every closed item of a project, whatever it closed as: whether the mirror has anything.
    public func closedCount(project: String) -> Int {
        items.filter { $0.project == project && $0.kind != .project && !$0.status.isOpen }.count
    }

    public func reviewedCount(project: String) -> (reviewed: Int, total: Int) {
        let own = items.filter { $0.project == project && $0.kind != .project }
        return (own.filter(\.reviewed).count, own.count)
    }

    /// Every ID the allocator must not hand out again.
    public var usedIDs: Set<String> {
        var used = Set(items.map(\.id))
        for item in items {
            used.formUnion(item.mentions)
            used.formUnion(item.blockedBy + item.sameAs + item.related)
        }
        used.formUnion(retired.files.keys)
        return used
    }

    /// The next ID under a parent: highest used number plus one, never a gap, because a gap may be a
    /// number whose history was lost. A deeper ID counts for its prefix, so R5.9.1 uses R5.9.
    public func nextID(under parent: Item) -> String {
        let prefix = parent.kind == .project ? parent.id : parent.id + "."
        var highest = 0
        for id in usedIDs where id.hasPrefix(prefix) {
            let digits = id.dropFirst(prefix.count).prefix { $0.isASCII && $0.isNumber }
            if let number = Int(digits), number > highest { highest = number }
        }
        return prefix + String(highest + 1)
    }

    /// Items with work left in a project, the project item itself not counted.
    public func openCount(project: String) -> Int {
        items.filter { $0.project == project && $0.kind != .project && $0.status.isOpen }.count
    }

    /// What sits below an item, over every level, or nil when nothing does. Open counts as the
    /// sidebar does, so the numbers add up: a project's `openCount` is the sum, over the items
    /// directly under it, of each one's own `open` here plus one for each of those items that is
    /// itself open. An item whose parent is missing belongs to no such sum, and `bocka check` says so.
    public func below(_ id: String) -> Below? {
        let items = subtree(of: id).dropFirst()
        guard !items.isEmpty else { return nil }
        return Below(open: items.filter { $0.status.isOpen }.count, total: items.count, direct: children(of: id).count)
    }

    /// Case-insensitive match on ID, title or body across every project. Matches on ID or title
    /// come first, each group in plan order.
    public func search(_ query: String) -> [Item] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        func named(_ item: Item) -> Bool {
            item.id.localizedCaseInsensitiveContains(needle) || item.title.localizedCaseInsensitiveContains(needle)
        }
        return items
            .filter { $0.kind != .project && (named($0) || $0.body.localizedCaseInsensitiveContains(needle)) }
            .sorted { (named($0) ? 0 : 1, $0.sourceLines?.start ?? 0, $0.id) < (named($1) ? 0 : 1, $1.sourceLines?.start ?? 0, $1.id) }
    }

    /// Notes with the text in their title or body.
    public func searchNotes(_ query: String) -> [Note] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        return notes.filter { $0.title.localizedCaseInsensitiveContains(needle) || $0.body.localizedCaseInsensitiveContains(needle) }
    }

    /// The notes a query names: by number when it is one, else by title or file name, ignoring
    /// case. More than one result means the query does not say which.
    public func notes(matching query: String) -> [Note] {
        let needle = query.trimmingCharacters(in: .whitespaces)
        guard !needle.isEmpty else { return [] }
        if let number = Int(needle) {
            let exact = notes.filter { Int($0.number) == number }
            if !exact.isEmpty { return exact }
        }
        return notes.filter { $0.title.localizedCaseInsensitiveContains(needle) || $0.name.localizedCaseInsensitiveContains(needle) }
    }

    /// The chain from the project down to the item's parent, top first.
    public func ancestors(of id: String) -> [String] {
        var chain: [String] = []
        var seen: Set<String> = [id]
        var at = byID[id]?.parent
        while let current = at, seen.insert(current).inserted {
            chain.insert(current, at: 0)
            at = byID[current]?.parent
        }
        return chain
    }
}

extension Store {
    /// True when `to` can be reached from `from` along blocked_by.
    public func blockedByCycle(from: String, to: String) -> Bool {
        var seen: Set<String> = []
        var stack = item(from)?.blockedBy ?? []
        while let next = stack.popLast() {
            if next == to { return true }
            if seen.insert(next).inserted { stack += item(next)?.blockedBy ?? [] }
        }
        return false
    }
}

/// The count on a header. `direct` is the part of `total` one level down.
public struct Below: Equatable, Sendable {
    public var open: Int
    public var total: Int
    public var direct: Int

    public init(open: Int, total: Int, direct: Int) {
        self.open = open
        self.total = total
        self.direct = direct
    }

    public func label(showClosed: Bool) -> String { showClosed ? "\(open)/\(total)" : "\(open)" }

    public var help: String {
        "\(open) open of \(total) \(total == 1 ? "item" : "items") below this one (\(direct) directly)"
    }
}

public struct CheckResult {
    public var errors: [String] = []
    public var warnings: [String] = []
    /// Mention targets found nowhere, with how many items name them. Some are not plan IDs at all.
    public var unresolved: [String: Int] = [:]
    /// Mention targets with no item that the archive names: closed work, expected.
    public var archived: [String: Int] = [:]
    /// Pairs of provisional key and the item holding the ID.
    public var conflicts: [(provisional: String, holder: String)] = []

    public var unresolvedMentionCount: Int { unresolved.values.reduce(0, +) }
    public var archivedMentionCount: Int { archived.values.reduce(0, +) }
}

extension Store {
    /// A line whose file is not in its folder, a file no line names, and a folder with no item. From the
    /// folder listings the load made: nothing here reads or downloads a picture.
    public func pictureWarnings() -> [String] {
        var warnings: [String] = []
        var named: [String: Set<String>] = [:]
        for item in items {
            for line in item.pictures {
                guard let owner = self.item(line.owner) else {
                    warnings.append("\(item.id): picture \(line.path) names \(line.owner), which is not in the plan")
                    continue
                }
                let folder = Pictures.folder(id: owner.id, project: owner.project)
                named[folder, default: []].insert(line.file)
                if pictureFolders[folder]?.contains(line.file) != true {
                    warnings.append("\(item.id): picture \(line.path) is named in the text and missing from \(folder)/")
                }
            }
        }
        for (folder, names) in pictureFolders.sorted(by: { $0.key < $1.key }) {
            let id = URL(fileURLWithPath: folder).lastPathComponent
            guard item(id) != nil else {
                warnings.append("\(folder)/: a picture folder for \(id), which is not in the plan")
                continue
            }
            for name in names where named[folder]?.contains(name) != true {
                warnings.append("\(folder)/\(name): no line of \(id) names it (a sync conflict copy, or a line taken out by hand)")
            }
        }
        return warnings
    }
}

extension Store {
    /// A claim older than this is worth a look.
    public static let staleClaimDays = 14

    /// How long ago, in the words of a warning: "under a minute", "3 hours", "5 days".
    public static func ageWords(_ seconds: TimeInterval) -> String {
        func count(_ n: Int, _ unit: String) -> String { "\(n) \(unit)\(n == 1 ? "" : "s")" }
        if seconds < 60 { return "under a minute" }
        if seconds < 3600 { return count(Int(seconds / 60), "minute") }
        if seconds < 86400 { return count(Int(seconds / 3600), "hour") }
        return count(Int(seconds / 86400), "day")
    }

    /// Whether a file name is one Bocka gives the temp file of a write: a dot, a UUID and `.tmp`.
    /// Nothing else is ever removed for being a leftover.
    public static func isOwnTempName(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.hasSuffix(".tmp"), name.count == 41 else { return false }
        return UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil
    }

    /// How old a leftover temp file must be before it is removed. A write takes moments; a younger
    /// file may still be one in progress, on this machine or in a folder a sync client is filling.
    public static let leftoverTempAge: TimeInterval = 86400

    /// Removes the temp files of Bocka's own naming that an interrupted write left more than a day
    /// ago, and says which, with their age. Never a younger one, never a file of another name, and
    /// nothing in a plan that refuses writes.
    public mutating func removeOldTemp(in dir: URL, now: Date = Date()) -> [(path: String, age: TimeInterval)] {
        guard !isReadOnly else { return [] }
        var removed: [(path: String, age: TimeInterval)] = []
        for path in leftoverTemp where Store.isOwnTempName((path as NSString).lastPathComponent) {
            guard let written = leftoverTempWritten[path], now.timeIntervalSince(written) >= Store.leftoverTempAge else { continue }
            do {
                try FileManager.default.removeItem(at: dir.appendingPathComponent(path))
                removed.append((path, now.timeIntervalSince(written)))
            } catch {
                continue   // still there: it stays in the warnings
            }
        }
        let gone = Set(removed.map(\.path))
        leftoverTemp.removeAll { gone.contains($0) }
        for path in gone { leftoverTempWritten[path] = nil }
        return removed
    }

    public func check(today: String = Mutator.utcDate(), now: Date = Date()) -> CheckResult {
        var result = CheckResult()
        result.errors += loadErrors
        result.errors += notLocal.map { "\($0): still in the cloud, not read" }
        for copy in conflictCopies {
            if copy.hasPrefix("\(ChangeLog.folder)/"), ChangeLog.monthOfCopy((copy as NSString).lastPathComponent) != nil {
                // A copy of the change log is folded back in by the next change, so it is a warning
                result.warnings.append("conflict copy: \(copy) is a sync client's copy of the change log. The next change folds its lines back into the log and removes it; merge it by hand only if it is still here after one.")
            } else {
                result.warnings.append("conflict copy: \(copy) was left by a sync client, which means two machines edited at once. It is not loaded; merge it by hand and delete it.")
            }
        }
        for temp in leftoverTemp {
            let age = leftoverTempWritten[temp].map { ", \(Store.ageWords(now.timeIntervalSince($0))) old" } ?? ""
            let fate = Store.isOwnTempName((temp as NSString).lastPathComponent)
                ? "an interrupted write left it; bocka check removes it once it is a day old"
                : "not a name Bocka gives its temp files, so it is left alone"
            result.warnings.append("leftover temp file: \(temp)\(age) (\(fate))")
        }
        result.warnings += pictureWarnings()
        for file in files where file.stem != file.id {
            result.errors.append("items/\(file.folder)/\(file.stem).md: the id is \(file.id)")
        }
        var seen: Set<String> = []
        for item in items where !seen.insert(item.id).inserted {
            result.errors.append("duplicate id \(item.id)")
        }
        for file in files {
            if let item = item(file.id), item.project != file.folder {
                result.errors.append("items/\(file.folder)/\(file.stem).md: project is \(item.project)")
            }
        }
        let noteNames = Set(notes.map(\.name))
        for item in items {
            if item.kind == .project {
                if item.parent != nil { result.errors.append("\(item.id): a project has no parent") }
            } else if let parent = item.parent {
                if self.item(parent) == nil { result.errors.append("\(item.id): parent \(parent) does not exist") }
            } else {
                result.errors.append("\(item.id): no parent")
            }
            if let holder = item.definedIn, self.item(holder) == nil, !noteNames.contains(holder) {
                result.errors.append("\(item.id): defined_in \(holder) does not exist")
            }
            if let holder = item.conflictsWith {
                if self.item(holder) == nil {
                    result.errors.append("\(item.id): conflicts_with \(holder) does not exist")
                } else {
                    result.conflicts.append((item.id, holder))
                    result.warnings.append("conflict to resolve: \(item.id) and \(holder) claim the same plan ID")
                }
            }
            for target in item.mentions where self.item(target) == nil {
                if retired.contains(target) {
                    result.archived[target, default: 0] += 1
                } else {
                    result.unresolved[target, default: 0] += 1
                }
            }
            for type in LinkType.allCases {
                for target in item[keyPath: type.keyPath] where self.item(target) == nil && !retired.contains(target) {
                    result.errors.append("\(item.id): \(type.rawValue) \(target) does not exist")
                }
            }
            if retired.contains(item.id) {
                result.errors.append("\(item.id): in the store and in the retired list")
            }
            if item.status.isOpen, let done = ancestors(of: item.id).last(where: { self.item($0)?.status == .done }) {
                result.warnings.append("\(item.id): \(item.status.rawValue) under \(done), which is done")
            }
            if !item.ownerOptions.isEmpty {
                if item.ownerDecision == nil { result.warnings.append("\(item.id): owner_options with no owner_decision") }
                if !OwnerOptions.allowed.contains(item.ownerOptions.count) {
                    result.warnings.append("\(item.id): owner_options has \(item.ownerOptions.count), not two to four")
                }
            }
            if item.status.isOpen, item.lacksOptions { result.warnings.append("\(item.id): owner_decision has no options yet") }
            if item.status.isOpen, item.hasMarker("owner") { result.warnings.append("\(item.id): an owner marker has no options") }
            if item.ownerDiscuss != nil, item.ownerDecision == nil { result.warnings.append("\(item.id): owner_discuss with no owner_decision") }
            if item.ownerProblem != nil, !item.status.isOpen { result.warnings.append("\(item.id): owner_problem on a closed item") }
            if (item.claimedBy == nil) != (item.claimed == nil) {
                result.errors.append("\(item.id): claimed_by and claimed go together")
            }
            if let name = item.claimedBy {
                let readiness = readiness(of: item)
                if readiness.state != .inProgress {
                    result.warnings.append("\(item.id): claimed by \(name), but not workable: \(readiness.reason)")
                }
                if let since = item.claimed.flatMap(Export.day), let now = Export.day(today),
                   let days = Calendar.utc.dateComponents([.day], from: since, to: now).day, days > Store.staleClaimDays {
                    result.warnings.append("\(item.id): claimed by \(name) \(days) days ago")
                }
            }
            for target in item.blockedBy {
                if let status = self.item(target)?.status, status == .declined || status == .killed {
                    result.warnings.append("\(item.id): blocked_by \(target), which is \(status.rawValue). The link is stale.")
                }
                if ancestors(of: item.id).contains(target) {
                    result.warnings.append("\(item.id): blocked_by its own ancestor \(target). The link means nothing.")
                } else if ancestors(of: target).contains(item.id) {
                    result.warnings.append("\(item.id): blocked_by its own descendant \(target). The link means nothing.")
                }
            }
            // Imported items carry what the plan said; anything made here must follow the rules.
            let imported = item.sourceLines != nil
            func report(_ message: String) {
                if imported {
                    result.warnings.append(message)
                } else {
                    result.errors.append(message)
                }
            }
            if item.status.requiresNote, item.statusNote == nil {
                report("\(item.id): status \(item.status.rawValue) has no status_note")
            }
            if let parent = item.parent.flatMap({ self.item($0) }), !KindRules.allows(item.kind, under: parent.kind) {
                report("\(item.id): \(item.kind.rawValue) under the \(parent.kind.rawValue) \(parent.id)")
            }
        }
        for item in items where blockedByCycle(from: item.id, to: item.id) {
            result.errors.append("\(item.id): blocked_by cycle")
        }
        for item in items {
            var seenChain: Set<String> = [item.id]
            var at = item.parent
            while let current = at {
                if !seenChain.insert(current).inserted {
                    result.errors.append("\(item.id): parent cycle through \(current)")
                    break
                }
                at = self.item(current)?.parent
            }
        }
        return result
    }
}

/// The acceptance test: the spans read back from disk, in source order, are the source file.
public struct Accounting: Equatable {
    public var spans = 0
    public var lines = 0
    public var bytes = 0
    public var sourceBytes = 0
    public var problems: [String] = []

    public var passed: Bool { problems.isEmpty && bytes == sourceBytes }

    public static func verify(_ store: Store, source: [UInt8]) -> Accounting {
        var result = Accounting()
        result.sourceBytes = source.count
        var parts: [(span: LineSpan, label: String, body: String)] = []
        for item in store.items where item.definedIn == nil {
            guard let span = item.sourceLines else { continue }
            parts.append((span, item.id, item.body))
        }
        for note in store.notes {
            guard let span = note.sourceLines else {
                result.problems.append("note \(note.name) has no source span")
                continue
            }
            parts.append((span, note.name, note.body))
        }
        parts.sort { $0.span.start < $1.span.start }
        result.spans = parts.count
        var expected = 1
        var at = 0
        for part in parts {
            if part.span.start != expected {
                result.problems.append("\(part.label) starts at line \(part.span.start), expected \(expected)")
            }
            expected = part.span.end + 1
            let body = Array(part.body.utf8)
            result.bytes += body.count
            result.lines += part.span.end - part.span.start + 1
            let end = at + body.count
            if end > source.count || !source[at..<end].elementsEqual(body) {
                result.problems.append("\(part.label) (lines \(part.span)) differs from the source at byte \(at)")
                break
            }
            at = end
        }
        if result.problems.isEmpty, at != source.count {
            result.problems.append("the spans cover \(at) of \(source.count) bytes")
        }
        return result
    }
}
