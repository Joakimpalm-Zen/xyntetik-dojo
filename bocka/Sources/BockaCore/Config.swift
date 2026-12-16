import Foundation

/// What the app and the CLI share: `~/.config/bocka/store` holds the folder in one line.
/// BOCKA_CONFIG_DIR moves it, so a test or a script never touches the real one.
public struct BockaConfig: Sendable {
    public var dir: URL

    public init(dir: URL) {
        self.dir = dir
    }

    public static func standard(environment: [String: String] = ProcessInfo.processInfo.environment) -> BockaConfig {
        if let path = environment["BOCKA_CONFIG_DIR"], !path.isEmpty {
            return BockaConfig(dir: URL(fileURLWithPath: path))
        }
        return BockaConfig(dir: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/bocka"))
    }

    private var storeFile: URL { dir.appendingPathComponent("store") }
    private var recentFile: URL { dir.appendingPathComponent("recent") }

    private func lines(_ url: URL) -> [String] {
        guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    /// The plan folder chosen on this machine. Nil when none is, and when the plan chosen is on another
    /// machine (`remote`).
    public var store: URL? {
        lines(storeFile).first.flatMap { RemotePlan.isRemote($0) ? nil : URL(fileURLWithPath: $0) }
    }

    /// The plan chosen when it is on another machine: the same line of the same file, in its ssh:// form.
    public var remote: RemotePlan? {
        lines(storeFile).first.flatMap { RemotePlan.isRemote($0) ? try? RemotePlan($0) : nil }
    }

    public func setRemote(_ plan: RemotePlan) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((plan.text + "\n").utf8).write(to: storeFile, options: .atomic)
    }

    public func setStore(_ url: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((url.standardizedFileURL.path + "\n").utf8).write(to: storeFile, options: .atomic)
        try remember(url)
    }

    private var lastLookFile: URL { dir.appendingPathComponent("last-look") }

    /// When the owner last looked at a plan on this machine: a log time, or nil. It lives here and not
    /// in the plan folder, so each machine keeps its own and the plan is not written.
    public func lastLook(at url: URL) -> String? {
        let path = url.standardizedFileURL.path
        return lines(lastLookFile).compactMap { line -> String? in
            guard let space = line.firstIndex(of: " "), line[line.index(after: space)...] == path else { return nil }
            return String(line[..<space])
        }.first
    }

    public func setLastLook(_ time: String, at url: URL) throws {
        let path = url.standardizedFileURL.path
        let others = lines(lastLookFile).filter { line in
            line.firstIndex(of: " ").map { line[line.index(after: $0)...] != path } ?? false
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data(((["\(time) \(path)"] + others).joined(separator: "\n") + "\n").utf8).write(to: lastLookFile, options: .atomic)
    }

    // MARK: An agent's changes

    private var changesDir: URL { dir.appendingPathComponent("changes") }

    /// One file per agent. A name that is not plain letters, digits, `.`, `_` or `-` gets a hashed file name.
    private func cursorFile(_ agent: String) -> URL {
        let plain = agent.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-".unicodeScalars.contains($0)) }
        let name = plain && !agent.hasPrefix(".") && !agent.isEmpty ? agent : "agent-" + ChangeCursor.hash(LogEntry(time: "", actor: agent, op: "", ids: [], changes: []))
        return changesDir.appendingPathComponent(name)
    }

    private func cursors(_ agent: String) -> [String: ChangeCursor] {
        guard let data = FileManager.default.contents(atPath: cursorFile(agent).path) else { return [:] }
        return (try? JSONDecoder().decode([String: ChangeCursor].self, from: data)) ?? [:]
    }

    /// Where an agent last looked at a plan on this machine, or nil before its first look.
    public func cursor(_ agent: String, at url: URL) -> ChangeCursor? {
        cursors(agent)[url.standardizedFileURL.path]
    }

    public func setCursor(_ cursor: ChangeCursor, _ agent: String, at url: URL) throws {
        var all = cursors(agent)
        all[url.standardizedFileURL.path] = cursor
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try FileManager.default.createDirectory(at: changesDir, withIntermediateDirectories: true)
        try encoder.encode(all).write(to: cursorFile(agent), options: .atomic)
    }

    private var coordinatorFile: URL { dir.appendingPathComponent("coordinator") }

    /// The Dojo pane that hears of the owner's changes to a plan when no claim holder can be named.
    /// A pane name means something only to this machine's Dojo, so it is kept here and not in the plan.
    public func coordinator(at url: URL) -> String? {
        let path = url.standardizedFileURL.path
        return lines(coordinatorFile).compactMap { line -> String? in
            guard let tab = line.firstIndex(of: "\t"), line[line.index(after: tab)...] == path else { return nil }
            return String(line[..<tab])
        }.first
    }

    /// Nil clears it.
    public func setCoordinator(_ pane: String?, at url: URL) throws {
        let path = url.standardizedFileURL.path
        let others = lines(coordinatorFile).filter { line in
            line.firstIndex(of: "\t").map { line[line.index(after: $0)...] != path } ?? false
        }
        let kept = (pane.map { ["\($0)\t\(path)"] } ?? []) + others
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data((kept.isEmpty ? "" : kept.joined(separator: "\n") + "\n").utf8).write(to: coordinatorFile, options: .atomic)
    }

    private var machineFile: URL { dir.appendingPathComponent("machine") }

    /// A random name for this machine, made on first use, so a claim's pane is never taken for a pane of
    /// the same name in another machine's Dojo. It says nothing about the machine. Nil if it cannot be kept.
    public var machine: String? {
        if let kept = lines(machineFile).first { return kept }
        let made = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(12)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data((made + "\n").utf8).write(to: machineFile, options: .withoutOverwriting)
        } catch {
            // Another process may have made it first: that one counts.
            return lines(machineFile).first
        }
        return String(made)
    }

    /// Latest first.
    public var recent: [URL] {
        lines(recentFile).map { URL(fileURLWithPath: $0) }
    }

    private func remember(_ url: URL) throws {
        let path = url.standardizedFileURL.path
        let kept = [path] + lines(recentFile).filter { $0 != path }
        try Data((kept.prefix(8).joined(separator: "\n") + "\n").utf8).write(to: recentFile, options: .atomic)
    }
}

/// Which store a run works on, and why.
public struct StoreLocation: Equatable, Sendable {
    public enum Source: String, Sendable {
        case flag, environment = "BOCKA_STORE", config = "config file"
    }

    public var url: URL
    public var source: Source

    /// `--store` or `--dir`, then BOCKA_STORE, then the config file. Nil means nothing is configured.
    public static func resolve(flag: String?, environment: [String: String], config: BockaConfig) -> StoreLocation? {
        if let flag { return StoreLocation(url: URL(fileURLWithPath: flag), source: .flag) }
        if let path = environment["BOCKA_STORE"], !path.isEmpty {
            return StoreLocation(url: URL(fileURLWithPath: path), source: .environment)
        }
        return config.store.map { StoreLocation(url: $0, source: .config) }
    }
}

/// Who a CLI change is logged as: `--as`, then BOCKA_ACTOR, then the Dojo pane, then `cli`.
public enum Actor {
    public static let app = "owner"

    /// `--as`, then `BOCKA_ACTOR`, then the Dojo pane, then `cli`. A process's environment cannot follow
    /// a pane renamed after it started, so inside Dojo `pane` is asked for the name, and `DOJO_PANE` is
    /// what it falls back to. Outside Dojo it is never asked.
    public static func resolve(flag: String?, environment: [String: String], pane: () -> String? = { nil }) -> String {
        for candidate in [flag, environment["BOCKA_ACTOR"]] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        guard let started = environment["DOJO_PANE"], !started.isEmpty else { return "cli" }
        if let current = pane(), !current.isEmpty { return current }
        return started
    }

    /// The caller's own pane in the output of `dojo panes`, the line marked with a star.
    public static func markedPane(in listing: String) -> String? {
        for line in listing.split(separator: "\n") where line.hasPrefix("* ") {
            return line.split(whereSeparator: \.isWhitespace).dropFirst().first.map(String.init)
        }
        return nil
    }

    /// Asks `dojo panes`. Nil on any failure, and after a second at most: a write never waits on this.
    public static func askDojo() -> String? {
        let process = Process(), output = Pipe(), done = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["dojo", "panes"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return nil }
        guard done.wait(timeout: .now() + 1) == .success else {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return markedPane(in: String(decoding: output.fileHandleForReading.availableData, as: UTF8.self))
    }
}
