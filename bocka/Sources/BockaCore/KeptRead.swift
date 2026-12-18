#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// What a read of the plan kept of each item and note file, so that the next read takes again what did not
/// change and reads only the rest.
///
/// A file is taken again only when it is still the same file as it was read: the same device and inode,
/// size, modification time and change time, to the nanosecond. The change time moves with every write,
/// rename and change of mode, and no program can set it back, so a file written again with its old
/// modification time put back is still read again. A file written in the two seconds before the read
/// began is not kept at all: on a file system with coarse times a second write in the same tick would look
/// unchanged. What is kept is the file's bytes and their hash, and the item made from those bytes: the
/// stale-write guard (`Store.fileHashes`) holds the hash of exactly the bytes that were parsed, so a write
/// on an item shown from what was kept still refuses when the file on disk is not those bytes.
public struct KeptRead: Sendable {
    public struct Signature: Equatable, Sendable {
        var device: UInt64
        var inode: UInt64
        var size: Int64
        var modified: Int64
        var modifiedNanoseconds: Int64
        var changed: Int64
        var changedNanoseconds: Int64

        init(_ info: stat) {
            device = UInt64(truncatingIfNeeded: info.st_dev)
            inode = UInt64(truncatingIfNeeded: info.st_ino)
            size = Int64(info.st_size)
            #if canImport(Darwin)
            modified = Int64(info.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            changed = Int64(info.st_ctimespec.tv_sec); changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
            #else
            modified = Int64(info.st_mtim.tv_sec); modifiedNanoseconds = Int64(info.st_mtim.tv_nsec)
            changed = Int64(info.st_ctim.tv_sec); changedNanoseconds = Int64(info.st_ctim.tv_nsec)
            #endif
        }

        init(device: UInt64, inode: UInt64, size: Int64, modified: Int64, modifiedNanoseconds: Int64, changed: Int64, changedNanoseconds: Int64) {
            self.device = device
            self.inode = inode
            self.size = size
            self.modified = modified
            self.modifiedNanoseconds = modifiedNanoseconds
            self.changed = changed
            self.changedNanoseconds = changedNanoseconds
        }

        /// Written in the two seconds before `began`, or later: not to be taken again unread.
        func isRecent(_ began: Int64) -> Bool {
            modified >= began - KeptRead.settled || changed >= began - KeptRead.settled
        }
    }

    struct Entry: Sendable {
        var signature: Signature
        var bytes: [UInt8]
        var hash: String
        /// What the bytes were read as, once they were: nil for an entry from the index, read only if used.
        var item: Item?
        var note: Note?
    }

    /// How many seconds a file must be older than the read for it to be kept.
    static let settled: Int64 = 2

    /// The plan folder as it was read, and its device and inode: a folder put in its place is another plan.
    var plan: String
    var folder: Signature?
    /// By path relative to the plan, as `Store.fileHashes` has it.
    var entries: [String: Entry] = [:]

    public init() {
        plan = ""
    }

    init(plan: String, folder: Signature?) {
        self.plan = plan
        self.folder = folder
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }

    /// Whether this was kept from the plan at `plan`, the same folder now as then.
    func isOf(_ plan: String, folder: Signature?) -> Bool {
        guard self.plan == plan, let mine = self.folder, let now = folder else { return false }
        return mine.device == now.device && mine.inode == now.inode
    }

    static func signature(of path: String) -> Signature? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Signature(info)
    }

    /// The seconds since 1970 now, as the file system writes them.
    public static func now() -> Int64 {
        var spec = timespec()
        clock_gettime(CLOCK_REALTIME, &spec)
        return Int64(spec.tv_sec)
    }

    /// Reads a file, with the signature it had before its bytes were read. A file that changed while it
    /// was read is given no signature: its bytes are used once and not kept.
    static func read(_ path: String) throws -> (bytes: [UInt8], signature: Signature?) {
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        // the error a plain read gives, as the load said before it kept anything
        guard fd >= 0 else { return ([UInt8](try Data(contentsOf: URL(fileURLWithPath: path))), nil) }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { return ([UInt8](try Data(contentsOf: URL(fileURLWithPath: path))), nil) }
        var bytes = [UInt8]()
        bytes.reserveCapacity(min(65_536, max(0, Int(before.st_size))))
        var chunk = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = chunk.withUnsafeMutableBytes { readSome(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                return ([UInt8](try Data(contentsOf: URL(fileURLWithPath: path))), nil)
            }
            if n == 0 { break }
            bytes.append(contentsOf: chunk[0..<n])
        }
        var after = stat()
        let same = fstat(fd, &after) == 0 && Signature(after) == Signature(before) && Int64(bytes.count) == Int64(before.st_size)
        return (bytes, same ? Signature(before) : nil)
    }
}

@inline(__always)
private func readSome(_ fd: Int32, _ buffer: UnsafeMutableRawPointer?, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.read(fd, buffer, count)
    #else
    return Glibc.read(fd, buffer, count)
    #endif
}

// MARK: the index

extension KeptRead {
    static let magic = "bocka-read-index 1\n"

    /// The kept read as one file: a header, then each entry's line and its bytes.
    func encoded() -> [UInt8] {
        var out = [UInt8]()
        out.reserveCapacity(entries.values.reduce(0) { $0 + $1.bytes.count + 160 } + 256)
        func line(_ text: String) { out.append(contentsOf: Array(text.utf8)); out.append(0x0A) }
        out.append(contentsOf: Array(KeptRead.magic.utf8))
        line(plan)
        let f = folder ?? Signature(device: 0, inode: 0, size: 0, modified: 0, modifiedNanoseconds: 0, changed: 0, changedNanoseconds: 0)
        line("\(f.device) \(f.inode)")
        line("\(entries.count)")
        for path in entries.keys.sorted() {
            let entry = entries[path]!
            let s = entry.signature
            line([path, "\(s.device)", "\(s.inode)", "\(s.size)", "\(s.modified)", "\(s.modifiedNanoseconds)",
                  "\(s.changed)", "\(s.changedNanoseconds)", entry.hash, "\(entry.bytes.count)"].joined(separator: "\t"))
            out.append(contentsOf: entry.bytes)
            out.append(0x0A)
        }
        return out
    }

    /// The kept read from its file, or nil when anything in it is not as written: an index that is not
    /// whole is not used at all, and the plan is read whole. An entry whose bytes do not have its hash
    /// is left out, and its file read again.
    static func decoded(_ data: [UInt8]) -> KeptRead? {
        var at = 0
        func line() -> String? {
            guard let end = data[at...].firstIndex(of: 0x0A) else { return nil }
            let text = String(decoding: data[at..<end], as: UTF8.self)
            at = end + 1
            return text
        }
        guard data.starts(with: Array(magic.utf8)) else { return nil }
        at = magic.utf8.count
        guard let plan = line(), plan.hasPrefix("/") else { return nil }
        guard let folderLine = line() else { return nil }
        let folderParts = folderLine.split(separator: " ")
        guard folderParts.count == 2, let device = UInt64(folderParts[0]), let inode = UInt64(folderParts[1]) else { return nil }
        guard let countLine = line(), let count = Int(countLine), count >= 0 else { return nil }
        var kept = KeptRead(plan: plan, folder: Signature(device: device, inode: inode, size: 0, modified: 0, modifiedNanoseconds: 0,
                                                          changed: 0, changedNanoseconds: 0))
        for _ in 0..<count {
            guard let header = line() else { return nil }
            let parts = header.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 10, let d = UInt64(parts[1]), let i = UInt64(parts[2]), let size = Int64(parts[3]),
                  let m = Int64(parts[4]), let mn = Int64(parts[5]), let c = Int64(parts[6]), let cn = Int64(parts[7]),
                  let length = Int(parts[9]), length >= 0, length < data.count - at, data[at + length] == 0x0A else { return nil }
            let bytes = Array(data[at..<(at + length)])
            at += length + 1
            let hash = parts[8]
            // a damaged entry is passed over; its file is read again
            guard Int64(length) == size, sha256Hex(bytes) == hash, kept.entries[parts[0]] == nil else { continue }
            kept.entries[parts[0]] = Entry(signature: Signature(device: d, inode: i, size: size, modified: m, modifiedNanoseconds: mn,
                                                                changed: c, changedNanoseconds: cn),
                                           bytes: bytes, hash: hash)
        }
        return at == data.count ? kept : nil
    }
}

/// Keeps the last read of one plan for the next: in memory for a window, which reads the same plan again
/// and again, and in a private index for the command line, which is a new process each time. The index is
/// in Bocka's cache folder on this machine, never in the plan folder, and is never trusted over the files:
/// each entry is used only while its file is the same file it was read from, and an index that is not
/// whole is not used at all.
public final class ReadKeeper: @unchecked Sendable {
    private let lock = NSLock()
    private var kept: KeptRead?
    private var indexChecked = false
    /// The private index, for a keeper that does not live from one read to the next.
    public let index: URL?
    /// When a read begins, in seconds since 1970; a test sets it later, so that a file it wrote just now counts
    /// as settled.
    let clock: @Sendable () -> Int64

    public init(index: URL? = nil) {
        self.index = index
        clock = { KeptRead.now() }
    }

    init(index: URL?, clock: @escaping @Sendable () -> Int64) {
        self.index = index
        self.clock = clock
    }

    /// The keeper of the command line for `plan`: its index is in `reads` in Bocka's cache folder, named
    /// for the plan's path.
    public static func commandLine(for plan: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> ReadKeeper {
        let folder = RemoteCall.cacheFolder(environment: environment).appendingPathComponent("reads", isDirectory: true)
        let root = plan.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        if folder.standardizedFileURL.resolvingSymlinksInPath().pathComponents.starts(with: root) {
            return ReadKeeper()
        }
        let name = String(sha256Hex(Array(plan.standardizedFileURL.path.utf8)).prefix(32)) + ".index"
        return ReadKeeper(index: folder.appendingPathComponent(name))
    }

    /// Reads the plan, taking again what the last read kept of the files that did not change.
    public func load(_ dir: URL) throws -> Store {
        try load(dir, whole: false)
    }

    /// Reads every file of the plan, and keeps that: after a write found a file other than it was read.
    public func loadWhole(_ dir: URL) throws -> Store {
        try load(dir, whole: true)
    }

    /// Nothing is kept: the next read is whole.
    public func forget() {
        lock.lock()
        kept = nil
        indexChecked = true
        lock.unlock()
        if let index, let directory = privateDirectory(index) {
            defer { close(directory) }
            _ = unlinkat(directory, index.lastPathComponent, 0)
        }
    }

    private func load(_ dir: URL, whole: Bool) throws -> Store {
        let previous: KeptRead? = whole ? nil : lastKept()
        var store = try Store.load(dir, kept: previous, began: clock())
        lock.lock()
        kept = store.kept
        lock.unlock()
        if index != nil, store.keptChanged || previous == nil { save(store.kept) }
        store.kept = KeptRead()
        return store
    }

    private func lastKept() -> KeptRead? {
        lock.lock()
        defer { lock.unlock() }
        if kept == nil, !indexChecked, let index {
            indexChecked = true
            kept = readIndex(index)
        }
        return kept
    }

    // Keep a descriptor for the private directory through each operation.
    // A linked or shared folder means no disk cache for this read.
    private func privateDirectory(_ index: URL) -> Int32? {
        let directory = open(index.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        var info = stat()
        guard fstat(directory, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(directory)
            return nil
        }
        return directory
    }

    private func readIndex(_ index: URL) -> KeptRead? {
        guard let directory = privateDirectory(index) else { return nil }
        defer { close(directory) }
        let fd = openat(directory, index.lastPathComponent, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0, info.st_size > 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? file.readToEnd() else { return nil }
        return KeptRead.decoded(Array(data))
    }

    /// Written whole beside itself and renamed over the last, readable by this user alone. A write that
    /// fails leaves the index as it was or none; either is read safely.
    private func save(_ kept: KeptRead) {
        guard let index else { return }
        let fm = FileManager.default
        let folder = index.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return }
        guard let directory = privateDirectory(index) else { return }
        defer { close(directory) }
        let temp = ".\(index.lastPathComponent).\(getpid()).\(UUID().uuidString).tmp"
        let fd = openat(directory, temp, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let bytes = kept.encoded()
        var written = 0
        let whole = bytes.withUnsafeBytes { buffer -> Bool in
            while written < buffer.count {
                let n = write(fd, buffer.baseAddress! + written, buffer.count - written)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                written += n
            }
            return true
        }
        if close(fd) != 0 || !whole || renameat(directory, temp, directory, index.lastPathComponent) != 0 {
            _ = unlinkat(directory, temp, 0)
        }
    }
}
