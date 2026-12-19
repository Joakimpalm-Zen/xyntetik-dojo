import Foundation
#if canImport(Darwin)
private let systemWrite = Darwin.write
#else
import Glibc
private let systemWrite = Glibc.write
#endif

/// The harness a pane runs. `runner` is the local model server the pi panes talk to, not a harness:
/// messages are never sent to it. `shell` exists only for the launch smoke test.
public enum HarnessKind: String, Codable, CaseIterable, Sendable {
    case claude, codex, pi, agy, deshi, runner, shell

    /// Accepts legacy `"harness"` saved in pane/preference files as `.deshi`.
    public static func fromSaved(_ raw: String) -> HarnessKind? {
        if raw == "harness" { return .deshi }
        return HarnessKind(rawValue: raw)
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let kind = HarnessKind.fromSaved(raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown HarnessKind: \(raw)"))
        }
        self = kind
    }

    /// The coding agents the picker offers in its first row; Runner has a row of its own.
    public static let pickable: [HarnessKind] = [.claude, .codex, .pi, .agy, .deshi]

    /// A coding agent, which a coordinator's roles apply to (D21.2); Runner and the shell are not.
    public var isAgent: Bool { HarnessKind.pickable.contains(self) }

    /// A local-model harness backed by Xyntetik Runner.
    public var usesRunner: Bool { self == .pi || self == .deshi }

    public var title: String {
        switch self {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .pi: return "pi"
        case .agy: return "Antigravity"
        case .deshi: return "Deshi"
        case .runner: return "Runner"
        case .shell: return "Shell"
        }
    }
}

/// What a pane is doing, as far as the bus knows.
/// The bus types into a pane only when it is `idle`.
public enum PaneState: String, Codable, Sendable {
    case starting, running, idle, prompt, exited
}

/// What a pane has to tell the owner: it stopped at a prompt, or its turn finished.
public enum Attention: String, Sendable {
    case prompt, finished
}

/// A harness's session id, as it may go on a command line: it comes from a hook or a file, so it must not be
/// able to read as a flag.
public enum SessionId {
    public static func isValid(_ id: String) -> Bool {
        guard let first = id.unicodeScalars.first, id.count <= 128 else { return false }
        let word = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: "\u{0}"..."\u{7F}"))
        return word.contains(first) && id.unicodeScalars.allSatisfy { word.contains($0) || $0 == "-" || $0 == "_" }
    }
}

/// What a pane may do without asking (D21.1). Claude, Codex and agy have permission prompts of their own,
/// which a pane keeps unless the owner ticks "Skip permission prompts" in the picker. pi has none: it
/// runs its tools without asking, so a pi pane is unrestricted whatever the tick says. Runner and the
/// shell are not agents.
public enum Permissions {
    /// The harness has permission prompts the tick can switch off.
    public static func canAsk(_ kind: HarnessKind) -> Bool {
        kind == .claude || kind == .codex || kind == .agy || kind == .deshi
    }

    /// An unattended worker refuses prompts. Never turn a disabled picker
    /// tick into a permission bypass, including on reopen or downgrade.
    public static func launchModes(_ kind: HarnessKind, unrestricted: Bool, unattended: Bool)
        -> (unrestricted: Bool, unattended: Bool) {
        let worker = kind == .deshi && unattended
        return (unrestricted && !worker, worker)
    }

    public static let deshiNote = "Skip permission prompts lets Deshi act without asking except on truncated tool calls completed by Runner. This choice is remembered.\n"
        + "Unattended runs tools automatically and refuses requests that need approval. It leaves the saved Skip choice alone."

    /// The pane acts without the harness asking first; its header says so.
    public static func unrestricted(_ kind: HarnessKind, ticked: Bool) -> Bool {
        switch kind {
        case .claude, .codex, .agy, .deshi: return ticked
        case .pi: return true
        case .runner, .shell: return false
        }
    }

    /// The harnesses the owner last opened a pane of with the tick (one per line, in ~/.dojo/unrestricted),
    /// so the picker starts each the way it was last chosen. None on a fresh install.
    public static func remembered(_ file: URL) -> Set<HarnessKind> {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return Set(text.split(separator: "\n").compactMap { HarnessKind.fromSaved(String($0)) }.filter(canAsk))
    }

    /// Records the tick a pane of `kind` was opened with, and returns the harnesses now remembered.
    @discardableResult
    public static func remember(_ kind: HarnessKind, ticked: Bool, unattended: Bool = false, in file: URL) -> Set<HarnessKind> {
        var kinds = remembered(file)
        guard canAsk(kind), !unattended else { return kinds }
        if ticked { kinds.insert(kind) } else { kinds.remove(kind) }
        let text = kinds.map(\.rawValue).sorted().map { $0 + "\n" }.joined()
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? text.write(to: file, atomically: true, encoding: .utf8)
        return kinds
    }
}

/// Runner on this computer: started through the controller from the Runner tab, never as a pane. A Runner pane is
/// only for an SSH host.
public enum LocalRunner {
    /// What a request for a Runner pane on this computer is told.
    public static let refusal = "Runner on this computer starts from the Runner tab: choose Start Primary there."
    /// What becomes of a saved Runner pane of this computer when the saved panes reopen.
    public static func notReopened(_ name: String) -> String {
        "\(name) was not reopened: Runner on this computer now starts from the Runner tab, with Start Primary."
    }

    /// The (+) sheet's one line for Pi and Deshi: which Runner the pane will use. Text, not a control. Empty for the
    /// other agents. `hostPane` names the Runner pane open on that host, `controller` says the Runner tab is there.
    /// On this computer the sheet does not know the role each agent is given, so it names none.
    public static func pickerLine(kind: HarnessKind, host: String, hostPane: String?, controller: Bool) -> String {
        guard kind.usesRunner else { return "" }
        if !host.isEmpty {
            if let hostPane { return "Uses the Runner pane \(hostPane) on \(host)." }
            return "Uses what answers on port 8080 of \(host). The Runner tab can open a Runner pane there."
        }
        guard controller else { return "Uses what answers on 127.0.0.1:8080." }
        return "Uses the Runner role assigned to it, or a Runner pane on an SSH host when no role is set up. "
            + "Check the assigned role and available servers in the Runner tab."
    }
}

/// A pane as it can be opened again. No token: a reopened pane gets a new one.
public struct SavedPane: Codable, Equatable, Sendable {
    /// A Runner pane of this computer, from before Runner started from the Runner tab. It is not opened again.
    public var isLocalRunner: Bool { kind == .runner && host.isEmpty }

    public let kind: HarnessKind
    public let host: String
    public let directory: String
    public let name: String
    /// Opened with "Skip permission prompts" ticked (D21.1).
    public let unrestricted: Bool
    public let unattended: Bool
    public let session: String?
    /// The owner's coordinator (D21.2), and the panes this one may read as a worker.
    public let coordinator: Bool
    public internal(set) var mayRead: [String]
    public let issue: IssueLink?

    public init(kind: HarnessKind, host: String, directory: String, name: String, unrestricted: Bool, unattended: Bool = false, session: String?,
                coordinator: Bool = false, mayRead: [String] = [], issue: IssueLink? = nil) {
        self.kind = kind
        self.host = host
        self.directory = directory
        self.name = name
        let modes = Permissions.launchModes(kind, unrestricted: unrestricted, unattended: unattended)
        self.unattended = modes.unattended
        self.unrestricted = modes.unrestricted
        self.session = session
        self.coordinator = coordinator
        self.mayRead = mayRead
        self.issue = kind == .deshi && host.isEmpty && issue?.valid == true ? issue : nil
    }

    // Until D21.1 a pane recorded `askFirst`, the opposite tick, with false meaning "no prompts". A file
    // written then reopens each pane the way it ran. Both keys are written, so an earlier build can still
    // read the file.
    private enum CodingKeys: String, CodingKey { case kind, host, directory, name, unrestricted, unattended, askFirst, session, coordinator, mayRead, issue }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ticked = try c.decodeIfPresent(Bool.self, forKey: .unrestricted)
            ?? !(c.decodeIfPresent(Bool.self, forKey: .askFirst) ?? true)
        // Validate individual fields here. Rebuilding the pane in load would
        // require copying every optional field a second time.
        let session = try c.decodeIfPresent(String.self, forKey: .session)
        let readers = try c.decodeIfPresent([String].self, forKey: .mayRead) ?? []
        try self.init(kind: c.decode(HarnessKind.self, forKey: .kind),
                      host: c.decode(String.self, forKey: .host),
                      directory: c.decode(String.self, forKey: .directory),
                      name: c.decode(String.self, forKey: .name),
                      unrestricted: ticked,
                      unattended: c.decodeIfPresent(Bool.self, forKey: .unattended) ?? false,
                      session: session.flatMap { SessionId.isValid($0) ? $0 : nil },
                      coordinator: c.decodeIfPresent(Bool.self, forKey: .coordinator) ?? false,
                      mayRead: readers.filter(PaneNames.isValid),
                      issue: c.decodeIfPresent(IssueLink.self, forKey: .issue))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(host, forKey: .host)
        try c.encode(directory, forKey: .directory)
        try c.encode(name, forKey: .name)
        try c.encode(unrestricted, forKey: .unrestricted)
        try c.encode(!unrestricted, forKey: .askFirst)
        if unattended { try c.encode(true, forKey: .unattended) }
        try c.encodeIfPresent(session, forKey: .session)
        try c.encodeIfPresent(issue, forKey: .issue)
        // written only when set, so a file without roles stays as an earlier build wrote it
        if coordinator { try c.encode(true, forKey: .coordinator) }
        if !mayRead.isEmpty { try c.encode(mayRead, forKey: .mayRead) }
    }
}

/// The open panes, kept in a file only the owner can read.
public enum SavedPanes {
    public static func save(_ panes: [SavedPane], to file: URL) {
        guard let data = try? JSONEncoder().encode(panes) else { return }
        _ = writePrivate(data, to: file, tempPrefix: "panes")
    }

    /// A new file only the owner can read, from the moment it exists: the mode is set as it is created.
    static func openPrivate(_ file: URL) -> FileHandle? {
        let descriptor = open(file.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        return descriptor < 0 ? nil : FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// Writes `data` atomically with `0600` permissions from creation, checking full write and close.
    static func writePrivate(_ data: Data, to url: URL, tempPrefix: String) -> Bool {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temp = dir.appendingPathComponent(".\(tempPrefix)-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return false }
        let wrote = data.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = systemWrite(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        let closed = close(fd) == 0
        guard wrote, closed, rename(temp.path, url.path) == 0 else {
            unlink(temp.path)
            return false
        }
        return true
    }

    /// What can be trusted of the file: a pane with a bad name or host goes, a bad session id reopens fresh.
    public static func load(_ file: URL) -> [SavedPane] {
        guard let data = try? Data(contentsOf: file), let panes = try? JSONDecoder().decode([SavedPane].self, from: data) else { return [] }
        return panes.filter { PaneNames.isValid($0.name) && ($0.host.isEmpty || Hosts.isValid($0.host)) }
    }
}

/// What the owner can be taken to have seen.
public enum Seen {
    /// A pane counts as viewed when it has the keys with the app in front. Being on screen is not enough:
    /// in the overview every pane is, and a turn that finished there can still go unnoticed.
    public static func viewed<T: Equatable>(active: Bool, keys: T?, pane: T) -> Bool {
        active && keys == pane
    }

    /// The owner is at the window only with the app active and the window on screen. A minimized window
    /// leaves its app active, so being active alone says nothing.
    public static func inFront(active: Bool, windowOnScreen: Bool) -> Bool {
        active && windowOnScreen
    }

    /// A notification is for a pane the owner cannot see: the window is away, or another pane's tab is showing.
    public static func notifies<T: Equatable>(active: Bool, shown: T?, pane: T) -> Bool {
        !active || (shown != nil && shown != pane)
    }

    /// The same, asked of what the window shows.
    public static func notifies<T: Equatable>(active: Bool, shown: Shown<T>, pane: T) -> Bool {
        !active || !shown.shows(pane)
    }
}

/// What the window shows: the plan, the Runner, every pane together, or one pane on its own.
/// The strip of tabs holds them in this order: Bocka, Runner, All, then a tab for each pane.
public enum Shown<Pane: Equatable>: Equatable {
    case bocka
    case runner
    case all
    case pane(Pane)

    /// The pane that fills the window, when one does.
    public var pane: Pane? {
        if case .pane(let pane) = self { return pane }
        return nil
    }

    /// Whether a pane can be seen: with All every pane is, on a pane's own tab only that one, and on
    /// the plan's or the Runner's tab none.
    public func shows(_ pane: Pane) -> Bool {
        switch self {
        case .all: return true
        case .pane(let shown): return shown == pane
        case .bocka, .runner: return false
        }
    }
}

extension Shown: Sendable where Pane: Sendable {}

public enum PaneNames {
    /// First free name of the form kind-N.
    public static func next(for kind: HarnessKind, taken: Set<String>) -> String {
        var n = 1
        while taken.contains("\(kind.rawValue)-\(n)") { n += 1 }
        return "\(kind.rawValue)-\(n)"
    }

    /// The rule, as the window states it.
    public static let rule = "A name uses a-z, 0-9, '-', '_' or '.', up to 24 characters, and is not 'outside'."

    /// A user-set name: 1 to 24 characters, lowercase letters, digits, '-', '_' or '.', starting with a letter or digit.
    public static func isValid(_ name: String) -> Bool {
        guard (1...24).contains(name.count), let first = name.unicodeScalars.first else { return false }
        // D15 (b): the sender of every line from outside Dojo; a pane under that name could pass for it.
        guard name != Outside.sender else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789-_.")
        let leading = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789")
        return leading.contains(first) && name.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

public enum Hosts {
    /// An ssh destination: user@host, host or an ssh config alias. Never starts with '-'.
    public static func isValid(_ host: String) -> Bool {
        guard !host.isEmpty, host.count <= 255, !host.hasPrefix("-") else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@._-:[]")
        return host.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

/// Values the owner used before (hosts in ~/.dojo/hosts, folders in ~/.dojo/folders), latest first, one per
/// line. The picker offers them so an address or a path is typed once.
public enum RecentHosts {
    public static let limit = 8

    public static func load(_ file: URL, valid: (String) -> Bool = Hosts.isValid) -> [String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        var seen = Set<String>()
        return text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { valid($0) && seen.insert($0).inserted }
            .prefix(limit).map { $0 }
    }

    /// Puts `value` first and writes the file. Returns the new list.
    @discardableResult
    public static func remember(_ value: String, in file: URL, valid: (String) -> Bool = Hosts.isValid) -> [String] {
        var values = load(file, valid: valid).filter { $0 != value }
        values.insert(value, at: 0)
        values = Array(values.prefix(limit))
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? (values.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        return values
    }

    /// A start folder as typed: anything non-empty on one line.
    public static func isFolder(_ s: String) -> Bool { !s.isEmpty && !s.contains("\n") }
}

/// The window's tabs: the overview (nil, every pane in the grid) and one tab per pane, in pane order.
public enum TabOrder {
    /// The tab after `current`: the overview leads to the first pane, the last pane back to the overview.
    public static func next<T: Equatable>(after current: T?, in panes: [T]) -> T? {
        guard let current, let i = panes.firstIndex(of: current) else { return panes.first }
        return i + 1 < panes.count ? panes[i + 1] : nil
    }

    /// The tab before `current`: the overview leads to the last pane, the first pane back to the overview.
    public static func previous<T: Equatable>(before current: T?, in panes: [T]) -> T? {
        guard let current, let i = panes.firstIndex(of: current) else { return panes.last }
        return i > 0 ? panes[i - 1] : nil
    }

    /// The strip in its order: the tabs the app has before the panes, then one for each pane.
    public static func strip<T>(_ fixed: [Shown<T>], panes: [T]) -> [Shown<T>] {
        fixed + panes.map { .pane($0) }
    }

    /// The tab `step` places on from `current`, round the strip. A tab that is no longer in the strip
    /// counts as All, as a closed pane's tab leaves the overview behind.
    public static func step<T>(_ step: Int, from current: Shown<T>, in strip: [Shown<T>]) -> Shown<T> {
        guard !strip.isEmpty else { return .all }
        let now = strip.firstIndex(of: current) ?? strip.firstIndex(of: .all) ?? 0
        return strip[((now + step) % strip.count + strip.count) % strip.count]
    }

    /// Which of the `remaining` panes takes the keys when the pane at `index` closes.
    public static func heir(of index: Int, among remaining: Int) -> Int? {
        remaining > 0 ? min(index, remaining - 1) : nil
    }
}
