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

/// One model the Runner start script found to fit this machine (a line of ~/.dojo/runner/fits):
/// the roster id, the `REPO:STEM` spelling `runner -hf` takes, the serve flags and the resident GiB.
public struct RunnerFit: Equatable, Sendable {
    public let id: String
    public let spelling: String
    public let flags: String
    public let resident: String

    /// Parses the file's tab-separated lines; a line with fewer than four fields is skipped.
    public static func parse(_ text: String) -> [RunnerFit] {
        text.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count >= 4, !f[0].isEmpty, f[1].contains(":") else { return nil }
            return RunnerFit(id: f[0], spelling: f[1], flags: f[2], resident: f[3])
        }
    }

    /// The file name stem the spelling names, as Runner reports the served model.
    public var stem: String { String(spelling.split(separator: ":").last ?? "") }
}

/// Optional Runner context-length choice stored in ~/.dojo/runner/context (empty means Auto).
public enum RunnerContext {
    public static let minimum = 16384
    public static let presets: [(value: String, label: String)] = [
        ("", "Auto"),
        ("16384", "16k"),
        ("32768", "32k"),
        ("65536", "64k"),
        ("131072", "128k"),
        ("167936", "164k"),
        ("262144", "256k"),
    ]

    /// Loads a saved context choice; returns "" (Auto) when absent, invalid, or below minimum.
    public static func load(_ file: URL) -> String {
        guard let raw = try? String(contentsOf: file, encoding: .utf8) else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let n = Int(trimmed), n >= minimum else { return "" }
        return String(n)
    }

    /// Saves a context choice, or removes the file when empty (Auto).
    public static func save(_ value: String, to file: URL) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let n = Int(trimmed), n >= minimum {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? (String(n) + "\n").write(to: file, atomically: true, encoding: .utf8)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Extracts the `-c <n>` value from serve flags, if present.
    public static func flagContext(in flags: String) -> Int? {
        let words = flags.split(whereSeparator: \.isWhitespace).map(String.init)
        for i in 0..<words.count {
            if (words[i] == "-c" || words[i] == "--ctx-size"), i + 1 < words.count, let n = Int(words[i + 1]) {
                return n
            }
        }
        return nil
    }

    /// Short human label for a token count (e.g. 131072 -> "128k", 167936 -> "164k").
    public static func shortLabel(_ tokens: Int) -> String {
        if tokens % 1024 == 0 { return "\(tokens / 1024)k" }
        return "\(tokens)"
    }

    /// Label shown on the Context button: "Auto (128k)" when empty and autoFlags has -c, else the preset/short label.
    public static func displayLabel(for value: String, autoFlags: String = "") -> String {
        if value.isEmpty {
            if let auto = flagContext(in: autoFlags) { return "Auto (\(shortLabel(auto)))" }
            return "Auto"
        }
        if let match = presets.first(where: { $0.value == value }) { return match.label }
        if let n = Int(value) { return shortLabel(n) }
        return "Auto"
    }

    /// Returns `flags` with `-c <n>` replaced by `-c <context>` when a manual context is selected.
    public static func effectiveFlags(_ flags: String, context: String) -> String {
        guard let n = Int(context), n >= minimum else { return flags }
        let words = flags.split(whereSeparator: \.isWhitespace).map(String.init)
        var out: [String] = []
        var replaced = false
        var i = 0
        while i < words.count {
            if words[i] == "-c" || words[i] == "--ctx-size" {
                out.append("-c")
                out.append(String(n))
                replaced = true
                i += 2
                continue
            }
            if words[i].hasPrefix("-c=") || words[i].hasPrefix("--ctx-size=") {
                out.append("-c")
                out.append(String(n))
                replaced = true
                i += 1
                continue
            }
            out.append(words[i])
            i += 1
        }
        if !replaced {
            out.append("-c")
            out.append(String(n))
        }
        return out.joined(separator: " ")
    }
}

/// Parses an optional local Runner override (~/.dojo/runner/local or ~/.dojo/runner/local.saved)
/// so the picker displays it as a selectable model alongside the roster.
public struct RunnerLocalOverride: Equatable, Sendable {
    public static let spelling = "local"
    public let file: String
    public let args: String
    public let active: Bool

    public var id: String {
        let base = (file as NSString).lastPathComponent
        return base.hasSuffix(".gguf") ? String(base.dropLast(5)) : base
    }

    public var resident: String {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file),
              let bytes = attrs[.size] as? NSNumber else { return "local" }
        return String(format: "%.2f", bytes.doubleValue / 1073741824.0)
    }

    public var asFit: RunnerFit {
        RunnerFit(id: id, spelling: Self.spelling, flags: args.isEmpty ? "local override" : args, resident: resident)
    }

    public static func parse(_ text: String, active: Bool) -> RunnerLocalOverride? {
        var file = ""
        var args = ""
        for line in lines(of: text) {
            if line.isEmpty || line.hasPrefix("#") { continue }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = String(line[..<eq])
            let val = String(line[line.index(after: eq)...])
            if key == "file" { file = val }
            else if key == "args" { args = val }
        }
        guard !file.isEmpty else { return nil }
        return RunnerLocalOverride(file: file, args: args, active: active)
    }

    /// What the picker says about an override in place (D78).
    public struct Note: Equatable, Sendable {
        public let text: String
        /// Runner serves nothing until something is done.
        public let warns: Bool
    }

    /// Nil with no override in place: one set aside stops nothing.
    public static func note(in runnerHome: URL) -> Note? {
        let file = runnerHome.appendingPathComponent("local")
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        if let trouble = read(file).map(trouble) ?? "it cannot be read" {
            return Note(text: "The local override in ~/.dojo/runner/local cannot be served: \(trouble). Runner serves nothing until you fix it, remove it or choose a model here, which sets it aside.", warns: true)
        }
        return Note(text: "From the local override in ~/.dojo/runner/local, served in place of the roster. Choosing another model sets it aside.", warns: false)
    }

    /// The file as the shell takes it, byte for byte: text that is not UTF-8, in a comment say, does not make
    /// the rest unreadable.
    private static func read(_ file: URL) -> String? {
        (try? Data(contentsOf: file)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// The shell's lines end at a line feed alone; a String takes a carriage return and line feed as one character.
    private static func lines(of text: String) -> [String] {
        text.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
    }

    /// The shell's words are parted by spaces and tabs, not by every blank Unicode has.
    private static func words(_ text: String) -> [String] {
        text.unicodeScalars.split { $0 == " " || $0 == "\t" }.map { String($0) }
    }

    /// Why tools/runner-start.sh would refuse this override, or nil. The checks are that script's (`serve_local`),
    /// and OverrideVerdictTests holds the two together.
    /// NAME=VALUE, built once: the note is read again every few seconds while the app runs.
    private static let namedValue = try! NSRegularExpression(pattern: "^[A-Za-z_][A-Za-z0-9_]*=")

    private static func trouble(_ text: String) -> String? {
        var file = "", args = "", env = ""
        for line in lines(of: text) where !line.isEmpty && !line.hasPrefix("#") {
            guard let eq = line.firstIndex(of: "=") else { return "'\(line)' is not key=value" }
            let value = String(line[line.index(after: eq)...])
            switch String(line[..<eq]) {
            case "file": file = value
            case "args": args = value
            case "env": env = value
            case let key: return "unknown key '\(key)'"
            }
        }
        if file.isEmpty { return "it names no file" }
        if !file.hasPrefix("/") { return "file= must be an absolute path, and '\(file)' is not" }
        var folder: ObjCBool = false
        if !FileManager.default.fileExists(atPath: file, isDirectory: &folder) || folder.boolValue { return "it names \(file), which is not there" }
        let ours = ["-m", "--model", "-hf", "--hf", "--serve", "--port", "--tray"]
        if let word = words(args).first(where: ours.contains) { return "args may not set \(word)" }
        for pair in words(env) where namedValue.firstMatch(in: pair, range: NSRange(pair.startIndex..., in: pair)) == nil {
            return "env '\(pair)' is not NAME=VALUE"
        }
        return nil
    }

    /// Loads active `local` if present, otherwise `local.saved` (previously parked by the picker).
    public static func load(in runnerHome: URL) -> RunnerLocalOverride? {
        let activeURL = runnerHome.appendingPathComponent("local")
        if let text = read(activeURL),
           let parsed = parse(text, active: true) {
            return parsed
        }
        let savedURL = runnerHome.appendingPathComponent("local.saved")
        if let text = read(savedURL),
           let parsed = parse(text, active: false) {
            return parsed
        }
        return nil
    }

    /// `local.saved-20261215-223000`, in UTC, with a number after it when that name is taken.
    private static func datedName(for file: URL, _ date: Date) -> URL {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyyMMdd-HHmmss"
        let name = file.path + "-" + format.string(from: date)
        var free = name, n = 2
        while FileManager.default.fileExists(atPath: free) { free = "\(name)-\(n)"; n += 1 }
        return URL(fileURLWithPath: free)
    }

    /// Activates or parks `~/.dojo/runner/local` when switching between local and roster models.
    public static func setActive(_ active: Bool, in runnerHome: URL, now: Date = Date()) {
        let activeURL = runnerHome.appendingPathComponent("local")
        let savedURL = runnerHome.appendingPathComponent("local.saved")
        let fm = FileManager.default
        if active {
            if !fm.fileExists(atPath: activeURL.path), fm.fileExists(atPath: savedURL.path) {
                try? fm.moveItem(at: savedURL, to: activeURL)
            }
        } else {
            guard fm.fileExists(atPath: activeURL.path) else { return }
            // One parked before may be the owner's own writing, so it is kept beside this one under a dated
            // name (D89). Where that fails nothing moves, and the override stays active.
            if fm.fileExists(atPath: savedURL.path) {
                guard (try? fm.moveItem(at: savedURL, to: datedName(for: savedURL, now))) != nil else { return }
            }
            try? fm.moveItem(at: activeURL, to: savedURL)
        }
    }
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
