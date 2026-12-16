#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// One file of a plan at one moment: where it is in the folder, how long it is, and what it holds.
public struct ManifestEntry: Codable, Equatable, Sendable {
    public var path: String
    public var size: Int
    public var sha256: String

    public init(path: String, size: Int, sha256: String) {
        self.path = path
        self.size = size
        self.sha256 = sha256
    }
}

/// Every file of a plan at one moment, sorted by path, with the token that moment had.
public struct PlanManifest: Codable, Equatable, Sendable {
    public var token: String
    public var files: [ManifestEntry]

    public init(token: String, files: [ManifestEntry]) {
        self.token = token
        self.files = files
    }
}

/// What a copy asks of the machine that holds the plan.
public protocol PlanHost {
    /// A short word that differs whenever the plan's files may have changed. Cheap to ask.
    func token() throws -> String
    func manifest() throws -> PlanManifest
    /// Up to `count` bytes of a file from `from`, and how long the file is now.
    func bytes(path: String, from: Int, count: Int) throws -> (data: Data, size: Int)
}

/// The host's side: the plan folder as a manifest, and its files by name. One of these lives as long
/// as a connection does, and remembers what it hashed.
public final class PlanSnapshot: PlanHost {
    private struct Known {
        var size: Int
        var modified: Int64
        var inode: UInt64
        var sha256: String
    }

    /// A change-log file as far as it has been hashed. The log only grows, so what was added is all
    /// that is read the next time; a file that shrank, or is another file now, is read whole again.
    private struct Growing {
        var inode: UInt64
        var bytes: Int
        var hasher: SHA256
    }

    public let dir: URL
    private let lockDirectory: URL?
    private var known: [String: Known] = [:]
    private var growing: [String: Growing] = [:]

    public init(dir: URL, lockDirectory: URL? = nil) {
        self.dir = dir
        let override = ProcessInfo.processInfo.environment["BOCKA_LOCK_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        self.lockDirectory = lockDirectory ?? override
    }

    /// The folders a plan's files are in, besides the two files at its top.
    static let folders = ["items", "notes", ChangeLog.folder]
    static let topFiles = [StoreMarkerFile.fileName, RetiredIDs.fileName]

    /// Whether a path names a file a copy may ask for: one of the two at the top, or one under the
    /// plan's three folders, no part of it hidden or pointing upward. The markers of this machine's
    /// own folder (READONLY, TRIAL) and an import's report are not the plan.
    public static func isPlanPath(_ path: String) -> Bool {
        if topFiles.contains(path) { return true }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, folders.contains(String(parts[0])) else { return false }
        return parts.allSatisfy { !$0.isEmpty && !$0.hasPrefix(".") } && !path.hasSuffix(".tmp")
            && !path.unicodeScalars.contains { $0 == "\n" || $0 == "\r" || $0 == "\0" }
    }

    private struct Stat {
        var size: Int
        var modified: Int64
        var inode: UInt64
        var isFile: Bool
        var isFolder: Bool
    }

    private func stat(_ path: String) -> Stat? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(path).path) else { return nil }
        let type = attributes[.type] as? FileAttributeType
        let modified = (attributes[.modificationDate] as? Date).map { Int64(($0.timeIntervalSince1970 * 1_000_000).rounded()) } ?? 0
        return Stat(size: (attributes[.size] as? NSNumber)?.intValue ?? 0, modified: modified,
                    inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
                    isFile: type == .typeRegular, isFolder: type == .typeDirectory)
    }

    /// Every file of the plan, by its path in the folder, sorted.
    public func planFiles() -> [String] {
        var out = PlanSnapshot.topFiles.filter { stat($0)?.isFile == true }
        for folder in PlanSnapshot.folders {
            guard let walker = FileManager.default.enumerator(atPath: dir.appendingPathComponent(folder).path) else { continue }
            for case let name as String in walker {
                let path = folder + "/" + name
                if PlanSnapshot.isPlanPath(path), stat(path)?.isFile == true { out.append(path) }
            }
        }
        return out.sorted()
    }

    /// From the attributes of every file of the plan, no file opened: its path, its length and the time
    /// it was last written. A write through Bocka moves it, and so does a file rewritten in place by
    /// hand or by another tool, which adds no line to the change log and leaves its folder's time as
    /// it was. A file that is added or removed changes the list. What it cannot see is a file changed
    /// to the same length with its time put back.
    public func token() throws -> String {
        guard StoreFolder.isStore(dir) else { throw StoreError("\(dir.path) is not a plan folder") }
        var lines: [String] = []
        for path in planFiles() {
            if let found = stat(path), found.isFile { lines.append("\(path) \(found.size) \(found.modified)") }
        }
        return sha256Hex(Array(lines.joined(separator: "\n").utf8))
    }

    /// Taken under the plan's write lock, so it is one moment: no write is half in it. A file whose
    /// length, time and inode are the ones from the last time is not read again.
    public func manifest() throws -> PlanManifest {
        guard StoreFolder.isStore(dir) else { throw StoreError("\(dir.path) is not a plan folder") }
        let lock = try StoreWriteLock(dir: dir, lockDirectory: lockDirectory)
        defer { withExtendedLifetime(lock) {} }
        let token = try token()
        var files: [ManifestEntry] = [], seen = Set<String>()
        for path in planFiles() {
            guard let found = stat(path), found.isFile else { continue }
            seen.insert(path)
            if let before = known[path], before.size == found.size, before.modified == found.modified, before.inode == found.inode {
                files.append(ManifestEntry(path: path, size: before.size, sha256: before.sha256))
                continue
            }
            let hash = path.hasPrefix(ChangeLog.folder + "/") ? try hashGrowing(path, found) : try hashWhole(path)
            known[path] = Known(size: hash.size, modified: found.modified, inode: found.inode, sha256: hash.sha256)
            files.append(ManifestEntry(path: path, size: hash.size, sha256: hash.sha256))
        }
        known = known.filter { seen.contains($0.key) }
        growing = growing.filter { seen.contains($0.key) }
        return PlanManifest(token: token, files: files)
    }

    private func hashWhole(_ path: String) throws -> (size: Int, sha256: String) {
        let data = try Data(contentsOf: dir.appendingPathComponent(path))
        return (data.count, sha256Hex([UInt8](data)))
    }

    private func hashGrowing(_ path: String, _ found: Stat) throws -> (size: Int, sha256: String) {
        let handle = try FileHandle(forReadingFrom: dir.appendingPathComponent(path))
        defer { try? handle.close() }
        var state = growing[path].flatMap { $0.inode == found.inode && $0.bytes <= found.size ? $0 : nil }
            ?? Growing(inode: found.inode, bytes: 0, hasher: SHA256())
        try handle.seek(toOffset: UInt64(state.bytes))
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            state.hasher.update(data: chunk)
            state.bytes += chunk.count
        }
        growing[path] = state
        return (state.bytes, state.hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    public func bytes(path: String, from: Int, count: Int) throws -> (data: Data, size: Int) {
        guard PlanSnapshot.isPlanPath(path), from >= 0, count > 0 else { throw StoreError("refused: \(path) is not a file of a plan") }
        let file = dir.appendingPathComponent(path)
        // A link out of the folder is not the plan's file, whatever its name.
        let inside = dir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        guard file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(inside), let found = stat(path), found.isFile else {
            throw StoreError("refused: no file \(path) in the plan")
        }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(from))
        let data = try handle.read(upToCount: min(count, PlanCopy.chunk)) ?? Data()
        return (data, found.size)
    }
}

/// A plan held by another machine, as this machine keeps it to read: every file as the host had it
/// at one moment, each checked against the host's sha256 before it takes its name here. It is in
/// this machine's cache, it is read-only, and it says where it is from and from when.
public struct PlanCopy {
    /// The most bytes asked for at a time.
    public static let chunk = 1 << 20
    /// The manifest the copy was last filled to, written last: a fill that stopped half way leaves
    /// the old one, so the next fill fetches again what the old one does not vouch for.
    public static let manifestFile = ".manifest.json"
    /// Where the copy is from and when it was filled.
    public static let stateFile = "COPY"

    public struct State: Codable, Equatable, Sendable {
        public var address: String
        /// When something was last fetched from the host, or taken away because the host no longer has
        /// it. A fill that finds the copy as the host has it does not move this.
        public var filled: String
        public var token: String
        /// When the host last said that the copy is as it has it, with nothing to fetch: a fill that
        /// had nothing to do, a window's regular question, or a command's answer. Nil when it has not
        /// said so since the last fetch, and in a copy from before this was kept.
        public var checked: String?

        public init(address: String, filled: String, token: String, checked: String? = nil) {
            self.address = address
            self.filled = filled
            self.token = token
            self.checked = checked
        }

        /// The time the copy is known to have been as the host had it: the last such answer, or the
        /// last fetch when there has been none since.
        public var asOf: String { checked ?? filled }
    }

    public struct Fill: Equatable, Sendable {
        public var files = 0
        public var fetched = 0
        public var removed = 0
        public var bytes = 0
        /// The files that were fetched, by path, and for a change-log file that only grew, by how much.
        public var names: [String] = []

        /// One line for a person: the counts, and which files when they are few. A change-log file
        /// counts as fetched whenever it grew, which is whenever anything in the plan changed.
        public var summary: String {
            var line = "\(files) files, \(fetched) fetched, \(removed) removed"
            if !names.isEmpty, names.count <= 8 { line += " (\(names.joined(separator: ", ")))" }
            return line
        }
    }

    /// How far a fill has come: of the files it has to fetch and of their bytes.
    public struct Progress: Equatable, Sendable {
        public var files = 0
        public var filesDone = 0
        public var bytes = 0
        public var bytesDone = 0

        /// "312 of 1769 files, 48 of 206 MB", for a line a person reads while they wait.
        public var words: String {
            func megabytes(_ count: Int) -> String { String(format: "%.0f", (Double(count) / 1_048_576).rounded(.up)) }
            return "\(filesDone) of \(files) files, \(megabytes(bytesDone)) of \(megabytes(bytes)) MB"
        }
    }

    public let dir: URL

    public init(dir: URL) {
        self.dir = dir
    }

    /// The copy's place for a plan: the user's cache, under the hash of what the plan is, which is
    /// who logs in where and the folder there. Where the host keeps its bocka is how the plan is
    /// reached, not which plan it is: an address with `?bocka=` and one without are one copy.
    public static func folder(for plan: RemotePlan, cache: URL? = nil) -> URL {
        let base = cache ?? RemoteCall.cacheFolder().appendingPathComponent("copies", isDirectory: true)
        let identity = "\(plan.destination):\(plan.port ?? 22)\(plan.path)"
        return base.appendingPathComponent(sha256Hex(Array(identity.utf8))).appendingPathComponent("plan", isDirectory: true)
    }

    public var state: State? {
        FileManager.default.contents(atPath: dir.appendingPathComponent(PlanCopy.stateFile).path).flatMap { try? JSONDecoder().decode(State.self, from: $0) }
    }

    private var lastManifest: [String: ManifestEntry] {
        guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(PlanCopy.manifestFile).path),
              let manifest = try? JSONDecoder().decode(PlanManifest.self, from: data) else { return [:] }
        return Dictionary(manifest.files.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private func size(_ path: String) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(path).path))
            .flatMap { ($0[.type] as? FileAttributeType) == .typeRegular ? ($0[.size] as? NSNumber)?.intValue : nil }
    }

    /// Notes that the host said, at `now`, that the copy is as it has it. Nothing when there is no
    /// copy, or it is of another state of the plan than the one the host answered for.
    public func noteChecked(_ now: String, token: String) {
        guard var state, state.token == token, state.checked != now else { return }
        state.checked = now
        try? JSONEncoder().encode(state).write(to: dir.appendingPathComponent(PlanCopy.stateFile), options: .atomic)
    }

    /// Brings the copy to the host's manifest. A file is fetched when the last complete fill does not
    /// vouch for it, checked against its sha256, and renamed in; a change-log file that only grew is
    /// fetched from where the copy's ends, and whole if the result does not check. What the host no
    /// longer has is removed. Throws, with the copy's own manifest untouched, when a file does not check.
    /// `progress` hears how far the fill has come: once before the first file, after every part of a
    /// file, and at the end.
    @discardableResult
    public func fill(from host: PlanHost, address: String, now: String, progress: ((Progress) -> Void)? = nil) throws -> Fill {
        let fm = FileManager.default
        let manifest = try host.manifest()
        let before = lastManifest
        var result = Fill(files: manifest.files.count)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for entry in manifest.files where !PlanSnapshot.isPlanPath(entry.path) {
            throw StoreError("refused: the host names \(entry.path), which is no file of a plan")
        }
        // What this fill has to fetch, counted first, so the one who waits sees how much is left.
        let toFetch = manifest.files.filter { !(before[$0.path] == $0 && size($0.path) == $0.size) }
        var state = Progress(files: toFetch.count, bytes: toFetch.reduce(0) { $0 + $1.size })
        progress?(state)
        for entry in toFetch {
            let have = size(entry.path)
            let target = dir.appendingPathComponent(entry.path)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            var data = Data()
            // The log only grows: what the copy has is kept when the host's file starts with it.
            let grown = entry.path.hasPrefix(ChangeLog.folder + "/") ? have.flatMap { $0 < entry.size && before[entry.path]?.size == $0 ? $0 : nil } : nil
            var name = entry.path
            let startedAt = state.bytesDone
            /// The file so far, in the count of the whole: what the file has, less what the copy had of it already.
            func heard(_ have: Int) {
                state.bytesDone = startedAt + have
                progress?(state)
            }
            if let grown, let head = fm.contents(atPath: target.path) {
                data = head
                try fetch(entry, from: grown, into: &data, host: host, counted: &result, heard: heard)
                if sha256Hex([UInt8](data)) != entry.sha256 { data = Data() } else { name += " grew by \(entry.size - grown) bytes" }
            }
            if data.isEmpty, entry.size > 0 {
                try fetch(entry, from: 0, into: &data, host: host, counted: &result, heard: heard)
            }
            guard data.count == entry.size, sha256Hex([UInt8](data)) == entry.sha256 else {
                throw StoreError("\(entry.path) from the host does not match its sha256: not kept, and the copy stays as it was filled last")
            }
            let temp = target.deletingLastPathComponent().appendingPathComponent(".\(target.lastPathComponent).tmp")
            try data.write(to: temp)
            guard rename(temp.path, target.path) == 0 else {
                throw StoreError("cannot put \(entry.path) in the copy: \(String(cString: strerror(errno)))")
            }
            result.fetched += 1
            result.names.append(name)
            state.filesDone += 1
            state.bytesDone = startedAt + entry.size
            progress?(state)
        }
        let wanted = Set(manifest.files.map(\.path))
        for folder in PlanSnapshot.folders {
            guard let walker = fm.enumerator(atPath: dir.appendingPathComponent(folder).path) else { continue }
            for case let name as String in walker {
                let path = folder + "/" + name
                if !wanted.contains(path), size(path) != nil {
                    try fm.removeItem(at: dir.appendingPathComponent(path))
                    result.removed += 1
                }
            }
        }
        try Data("A copy of a plan on another machine. Every change is made there.\n".utf8)
            .write(to: dir.appendingPathComponent(StoreMarker.readOnly), options: .atomic)
        // The two times say what they are: "filled" moves when this fill fetched or removed something,
        // "checked" when it found the copy as the host has it. It once wrote "filled" every time, so a
        // window opened three times on a plan nobody had changed showed three times for the last fetch.
        let asItWas = self.state
        let nothingToDo = result.fetched == 0 && result.removed == 0 && asItWas?.token == manifest.token && asItWas?.address == address
        let noted = nothingToDo ? State(address: address, filled: asItWas?.filled ?? now, token: manifest.token, checked: now)
                                : State(address: address, filled: now, token: manifest.token)
        try JSONEncoder().encode(noted)
            .write(to: dir.appendingPathComponent(PlanCopy.stateFile), options: .atomic)
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent(PlanCopy.manifestFile), options: .atomic)
        return result
    }

    private func fetch(_ entry: ManifestEntry, from start: Int, into data: inout Data, host: PlanHost, counted: inout Fill,
                       heard: (Int) -> Void = { _ in }) throws {
        var at = start
        while at < entry.size {
            let part = try host.bytes(path: entry.path, from: at, count: min(PlanCopy.chunk, entry.size - at))
            guard !part.data.isEmpty else { break }
            data.append(part.data)
            at += part.data.count
            counted.bytes += part.data.count
            heard(at)
        }
    }
}
