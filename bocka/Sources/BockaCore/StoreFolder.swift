#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

public struct StoreError: Error, Equatable, CustomStringConvertible {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// The `bocka-store` file at a store's root: `format: 1` and a name, as `key: value` lines.
public struct StoreMarkerFile: Equatable, Sendable {
    public static let fileName = "bocka-store"
    /// The highest format this build reads.
    public static let currentFormat = 8
    /// What a new store gets: it moves up only when it first uses something a later format added.
    public static let baseFormat = 1
    /// The format that added claims.
    public static let claimsFormat = 2
    /// The format that added the picklist: answers with a why, and the owner's wish to discuss.
    public static let picklistFormat = 4
    /// The format that added the owner's report of a problem with an action.
    public static let problemFormat = 5
    /// The format that added typed evidence on a close.
    public static let evidenceFormat = 6
    /// The format that added wake dates and re-verification: hold_until, verified, verify_every.
    public static let wakeFormat = 7
    /// The format that added the owner's priority queue: priority.
    public static let priorityFormat = 8

    public var format: Int
    public var name: String

    public init(format: Int = StoreMarkerFile.baseFormat, name: String) {
        self.format = format
        self.name = name
    }

    public init(parsing text: String) throws {
        var format: Int?
        var name: String?
        for line in text.split(separator: "\n") {
            let (key, value) = try FrontMatter.parseLine(String(line))
            guard case .scalar(let scalar) = value else { throw StoreError("bad line in \(Self.fileName): \(line)") }
            switch key {
            case "format": format = Int(scalar)
            case "name": name = scalar
            default: throw StoreError("unknown key \(key) in \(Self.fileName)")
            }
        }
        guard let format, let name else { throw StoreError("\(Self.fileName) needs a format number and a name") }
        self.init(format: format, name: name)
    }

    public func rendered() -> String { "format: \(format)\nname: \(name)\n" }
}

/// What a folder is, and how to make one into a store.
public enum StoreFolder {
    /// The marker, or nil on a folder from before markers. Refuses a format this build does not know.
    public static func readMarker(_ dir: URL, knownFormat: Int = StoreMarkerFile.currentFormat) throws -> StoreMarkerFile? {
        guard let data = FileManager.default.contents(atPath: dir.appendingPathComponent(StoreMarkerFile.fileName).path) else { return nil }
        let marker = try StoreMarkerFile(parsing: String(decoding: data, as: UTF8.self))
        if marker.format > knownFormat {
            throw StoreError("this plan folder has format \(marker.format), and this version of Bocka knows up to format \(knownFormat). Update Bocka to open it.")
        }
        return marker
    }

    /// Moves the marker up, atomically, so an older build refuses the folder as a whole. Never down.
    static func raiseFormat(_ dir: URL, to format: Int) throws {
        var marker = try readMarker(dir) ?? StoreMarkerFile(name: dir.lastPathComponent)
        guard marker.format < format else { return }
        marker.format = format
        let target = dir.appendingPathComponent(StoreMarkerFile.fileName)
        let temp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data(marker.rendered().utf8).write(to: temp)
        guard rename(temp.path, target.path) == 0 else {
            throw StoreError("cannot write \(StoreMarkerFile.fileName): \(String(cString: strerror(errno)))")
        }
    }

    public static func isStore(_ dir: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: dir.appendingPathComponent(StoreMarkerFile.fileName).path)
            || fm.fileExists(atPath: dir.appendingPathComponent("items").path)
    }

    /// Gives a plan another name. The format number stays as it is, and the write is atomic and takes
    /// the same lock as every other change, so it cannot cross a claim raising the format.
    public static func setName(_ dir: URL, to name: String, lockDirectory: URL? = nil) throws {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw StoreError("the plan name must be one line of text")
        }
        guard isStore(dir) else { throw StoreError("\(dir.path) is not a plan folder") }
        let override = ProcessInfo.processInfo.environment["BOCKA_LOCK_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
        let lock = try StoreWriteLock(dir: dir, lockDirectory: lockDirectory ?? override)
        defer { withExtendedLifetime(lock) {} }
        var marker = try readMarker(dir) ?? StoreMarkerFile(name: dir.lastPathComponent)
        marker.name = clean
        let target = dir.appendingPathComponent(StoreMarkerFile.fileName)
        let temp = dir.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try Data(marker.rendered().utf8).write(to: temp)
        guard rename(temp.path, target.path) == 0 else {
            throw StoreError("cannot write \(StoreMarkerFile.fileName): \(String(cString: strerror(errno)))")
        }
    }

    public static func writeMarker(_ dir: URL, name: String) throws {
        let clean = name.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty, !clean.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw StoreError("the plan name must be one line of text")
        }
        let marker = StoreMarkerFile(name: clean)
        try Data(marker.rendered().utf8).write(to: dir.appendingPathComponent(StoreMarkerFile.fileName))
    }

    /// A folder can become a store only when it holds nothing of anyone's.
    public static func requireEmpty(_ dir: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.path) else { return }
        if isStore(dir) { throw StoreError("\(dir.path) is already a plan folder. Open it instead.") }
        let present = try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }
        if !present.isEmpty {
            throw StoreError("\(dir.path) is not empty and is not a plan folder. A plan needs a folder of its own, so that nothing of yours is mixed in with it.")
        }
    }

    /// An empty store: the marker and the folders, and no projects yet.
    public static func create(at dir: URL, name: String? = nil) throws {
        try NetworkMount.require(local: dir)
        try requireEmpty(dir)
        let fm = FileManager.default
        for folder in ["items", "notes"] {
            try fm.createDirectory(at: dir.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        try writeMarker(dir, name: name ?? dir.lastPathComponent)
    }
}

/// File names, judged by shape alone. A sync client's conflict copy keeps the real name and adds to it.
enum FileShape {
    /// `R`, `AB`, `R5`, `R5.5`, `R8.7.1b`, `R13.1~L2992`.
    static func isItemStem(_ stem: String) -> Bool {
        let s = Array(stem.unicodeScalars)
        var i = 0
        while i < s.count, ("A"..."Z").contains(s[i]) { i += 1 }
        guard (1...3).contains(i) else { return false }
        if i == s.count { return true }
        func digits() -> Bool {
            let start = i
            while i < s.count, PlanLexer.isDigit(s[i]) { i += 1 }
            return i > start
        }
        guard digits() else { return false }
        while i < s.count, s[i] == "." {
            i += 1
            guard digits() else { return false }
        }
        if i < s.count, ("a"..."z").contains(s[i]) { i += 1 }
        if i + 1 < s.count, s[i] == "~", s[i + 1] == "L" {
            i += 2
            guard digits() else { return false }
        }
        return i == s.count
    }

    static func isProjectFolder(_ name: String) -> Bool {
        (1...3).contains(name.count) && name.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) }
    }

    /// `03-standing-rules`. A copy with a lowercase hostname suffix has the same shape and is missed.
    static func isNoteStem(_ stem: String) -> Bool {
        guard let dash = stem.firstIndex(of: "-"), stem[..<dash].allSatisfy({ $0.isASCII && $0.isNumber }), dash != stem.startIndex else { return false }
        return stem[stem.index(after: dash)...].unicodeScalars.allSatisfy { ("a"..."z").contains($0) || PlanLexer.isDigit($0) || $0 == "-" }
    }

    /// `2026-11`.
    static func isLogStem(_ stem: String) -> Bool {
        let s = Array(stem.unicodeScalars)
        return s.count == 7 && s[4] == "-" && s.enumerated().allSatisfy { $0.offset == 4 || PlanLexer.isDigit($0.element) }
    }
}

/// Whether a folder is on a file system that another machine serves. A plan folder there is not
/// opened: a mount is read through this machine's file cache, which can show another file's bytes
/// under a name (a server's file IDs are inode numbers, which its file system hands out again), and
/// the write lock is one machine's. The machine that holds the folder opens it; any other asks that
/// machine (`RemotePlan`).
public enum NetworkMount {
    /// The kinds of file system that are another machine's, as Linux names them in its mount table.
    /// A kind that starts with `nfs` is one too, and so is any FUSE mount of sshfs or rclone.
    static let kinds: Set<String> = ["cifs", "smb3", "smbfs", "smb2", "9p", "ceph", "glusterfs", "afs", "ncpfs", "lustre", "beegfs",
                                     "davfs", "fuse.sshfs", "fuse.rclone", "fuse.davfs2", "fuse.glusterfs", "fuse.s3fs", "fuse.gcsfuse"]

    static func isNetwork(kind: String) -> Bool { kind.hasPrefix("nfs") || kinds.contains(kind) }

    /// The kind of the file system `path` is on when it is a network one, from the text of Linux's
    /// mount table (/proc/self/mountinfo): the mount whose place is the longest start of the path.
    static func kind(of path: String, mountinfo: String) -> String? {
        var best: (place: String, kind: String)?
        for line in mountinfo.split(separator: "\n") {
            // "36 35 98:0 /mnt1 /mnt2 rw,noatime master:1 - ext3 /dev/root rw": the place is the fifth
            // word, the kind the first after the lone dash.
            let words = line.split(separator: " ")
            guard words.count >= 7, let dash = words.firstIndex(of: "-"), dash + 1 < words.count else { continue }
            let place = String(words[4]).replacingOccurrences(of: "\\040", with: " ")
            let under = place == "/" || path == place || path.hasPrefix(place + "/")
            if under, place.count >= (best?.place.count ?? 0) { best = (place, String(words[dash + 1])) }
        }
        return best.flatMap { isNetwork(kind: $0.kind) ? $0.kind : nil }
    }

    /// The kind of network file system a folder is on, or nil for a disk of this machine.
    public static func kind(of dir: URL) -> String? {
        // A folder that is not there yet is on the file system of the nearest folder that is.
        var there = dir.resolvingSymlinksInPath().standardizedFileURL
        while there.path != "/", !FileManager.default.fileExists(atPath: there.path) { there.deleteLastPathComponent() }
        let path = there.path
        #if canImport(Darwin)
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        // macOS says of every mount whether it is this machine's own.
        guard info.f_flags & UInt32(MNT_LOCAL) == 0 else { return nil }
        return withUnsafePointer(to: &info.f_fstypename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MFSTYPENAMELEN)) { String(cString: $0) }
        }
        #else
        guard let table = try? String(contentsOfFile: "/proc/self/mountinfo", encoding: .utf8) else { return nil }
        return kind(of: path, mountinfo: table)
        #endif
    }

    /// Why a plan folder on such a mount is not opened, and the two ways that work.
    public static func refusal(_ dir: URL, kind: String) -> String {
        "\(dir.path) is on a network mount (\(kind)). A plan folder is opened only by the machine whose disk holds it: "
            + "through a mount, this machine's file cache can show another file's bytes under a name, and two machines "
            + "cannot share the write lock. On the machine that holds the folder, open the folder itself. From this one, "
            + "name the plan by where it is: Open a Plan on Another Machine in the window, or bocka use ssh://user@host/path/to/plan."
    }

    /// Throws the refusal when the folder is on a network mount.
    public static func require(local dir: URL) throws {
        if let kind = kind(of: dir) { throw StoreError(refusal(dir, kind: kind)) }
    }
}
