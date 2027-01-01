#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// The Runner control plane as the window shows it. A look, and nothing else.
///
/// The control plane is a program of its own, `dojo-runner`, with a supervisor that starts and stops Runners.
/// The window does none of that here. It asks that program one thing, `status --if-running --json`, which
/// starts no supervisor and makes nothing, and shows the answer as text. Nothing is started, stopped, installed
/// or written by anything in this file, and no folder is chosen: the program is given this app's own
/// environment as it is.
///
/// The program is the one file named `dojo-runner` beside the app's own program, and only when it is a regular
/// file: a link there is not followed to another program. Where there is no such file the window has no Runner
/// tab at all.
///
/// The call has a time limit of its own. The program's own patience is longer (it gives a supervisor that is
/// ending up to twenty seconds), and a window does not wait that long: with no answer in time the program is
/// ended with all it started, and the tab says that it did not answer.
///
/// Everything read from the answer is text from outside. An address can carry a name and a password, and a
/// failure can quote one, so every string is passed through `shown` before it is kept: what this file hands
/// on has no credentials in it, whoever displays it.
public enum RunnerControl {
    public static let helperName = "dojo-runner"
    /// What the program is asked. The option is what makes it a look: a plain `status` starts a supervisor.
    public static let words = ["status", "--if-running", "--json"]
    public static let schema = "dojo.runner.v1"
    /// How long the window waits for the answer.
    public static let timeout: TimeInterval = 3
    /// Most of an answer that is read: the longest line the control plane's own contract allows.
    public static let answerMax = 1 << 20
    /// Most of one string that is shown.
    static let shownMax = 400

    public struct Supervisor: Equatable, Sendable {
        public let version: String
        public let pid: Int
        public let startedAt: String
        public let warnings: [String]
    }

    public struct Instance: Equatable, Sendable {
        public let name: String
        public let state: String
        public let startedBy: String
        public let profile: String?
        public let model: String?
        public let address: String?
        public let runnerVersion: String?
        public let warnings: [String]
        public let failure: String?
        public var release: String? = nil
    }

    public struct Endpoint: Equatable, Sendable {
        public let name: String
        public let address: String
        public let reachable: Bool
        public let server: String?
        public let runnerVersion: String?
        public let model: String?
    }

    public struct Status: Equatable, Sendable {
        public let supervisor: Supervisor
        public let instances: [Instance]
        public let endpoints: [Endpoint]
        public var roleLines: [String] = []
        /// Where the running supervisor listens, when the program said: an absolute path, for its readings only. A
        /// supervisor that has ended leaves nobody there, so nothing that connects there can start one.
        public var socket: String? = nil
    }

    /// What a look found. Each is its own case, so that no shell has to guess which of them an empty list is.
    public enum Seen: Equatable, Sendable {
        /// Something named `dojo-runner` is beside the app and is not used. Why.
        case notUsed(String)
        /// The program did not answer in this many seconds, and was ended.
        case silent(seconds: Int)
        /// It answered, and not in a form this Dojo reads. What was wrong.
        case unreadable(String)
        /// It answered that it cannot say: its own words.
        case refused(String)
        /// No supervisor runs. The look started none.
        case noSupervisor
        case status(Status)
    }

    /// One row of the tab. `warns` is for what the owner should not miss.
    public struct Line: Equatable, Sendable {
        public let text: String
        public let warns: Bool
        public init(_ text: String, warns: Bool = false) {
            self.text = text
            self.warns = warns
        }
    }

    // MARK: the program

    /// This app's own program, as a file: where a link was started, what the link leads to.
    public static func ownProgram() -> URL? {
        #if os(Linux)
        guard let path = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") else { return nil }
        return URL(fileURLWithPath: path)
        #else
        return Bundle.main.executableURL?.resolvingSymlinksInPath()
        #endif
    }

    /// The control program beside `program`: nil when there is none, a failure when what has the name is not
    /// used. It is a regular file that this user can run and that nobody else can change, the user's own or
    /// root's. A link is not followed: it could lead to any program.
    public static func helper(beside program: URL) -> Checked<URL>? {
        let file = program.deletingLastPathComponent().appendingPathComponent(helperName)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return nil }
        if info.st_mode & S_IFMT != S_IFREG { return .failure("\(file.path) is a link or no regular file, so it is not run") }
        if info.st_uid != getuid() && info.st_uid != 0 { return .failure("\(file.path) belongs to another user, so it is not run") }
        if info.st_mode & 0o022 != 0 { return .failure("\(file.path) can be changed by others, so it is not run") }
        if info.st_mode & 0o100 == 0 { return .failure("\(file.path) is not a program") }
        return .success(file)
    }

    // MARK: the look

    /// Asks the program, and gives what it answered. The program runs in a session of its own with this app's
    /// environment, its input and its errors nowhere. No answer in `timeout` seconds ends it and all it
    /// started, and so does giving the question up (a task that is cancelled, as when the window closes):
    /// nothing that was started to look outlives whoever wanted to know. `words` is for a test.
    public static func look(helper: URL, words: [String] = RunnerControl.words, timeout: TimeInterval = RunnerControl.timeout) async -> Seen {
        switch await Launcher.invoke(helper: helper, words: words, timeout: timeout, answerMax: answerMax) {
        case .response(let data, let exit): return read(data, exit: exit)
        case .failedToStart: return .unreadable("the control program could not be started")
        case .tooLong: return .unreadable("the control program's answer is longer than this Dojo reads")
        case .silent(let seconds): return .silent(seconds: seconds)
        }
    }

    /// What the program wrote, and the code it ended with, as what a look found.
    public static func read(_ output: Data, exit: Int32) -> Seen {
        if output.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) {
            // An older program takes the option for a mistake, says so on its other output and ends with 2.
            return .unreadable(exit == 2 ? "the control program beside this Dojo does not know how to look without starting anything"
                                         : "the control program said nothing and ended with \(exit)")
        }
        guard let envelope = try? JSONDecoder().decode(Envelope.self, from: output) else {
            return .unreadable("the control program's answer is not in the form this Dojo reads")
        }
        guard envelope.schema == schema else {
            return .unreadable("the control program answers in the form \(shown(envelope.schema)), and this Dojo reads \(schema)")
        }
        // A refusal is the program's own word, and it ends with a code of its own then.
        guard envelope.ok else {
            return .refused(shown(envelope.error?.message ?? "it gave no reason"))
        }
        // Whatever it wrote before, a program that ended badly has not answered well.
        guard exit == 0 else {
            return .unreadable("the control program answered and then ended with \(exit)")
        }
        // That no supervisor runs is said, as a supervisor that is none. An answer that names no supervisor at
        // all says nothing about it, and is not taken for that.
        guard let result = envelope.result, result.namesSupervisor else {
            return .unreadable("the control program's answer does not say whether a supervisor runs")
        }
        guard let supervisor = result.supervisor else { return .noSupervisor }
        // The same for its lists: none managed is an empty list, and no list is no answer.
        guard result.instances != nil, result.endpoints != nil else {
            return .unreadable("the control program's answer names a supervisor and does not say what it manages")
        }
        return .status(Status(
            supervisor: Supervisor(version: shown(supervisor.version), pid: supervisor.pid, startedAt: shown(supervisor.started_at),
                                   warnings: (supervisor.warnings ?? []).map(shown)),
            instances: (result.instances ?? []).map { i in
                Instance(name: shown(i.name), state: i.pause != nil && i.state == "stopped" ? "paused" : shown(i.state), startedBy: shown(i.started_by), profile: i.profile.map(shown),
                         model: (i.resident_model ?? i.override?.file).map { shown($0) + (i.override == nil ? "" : " · override") }, address: i.url_here.map(shown), runnerVersion: i.runner_version.map(shown),
                         warnings: (i.warnings ?? []).map(shown), failure: (i.failure?.message).map(shown),
                         release: (i.pause?.release?.message).map(shown))
            },
            endpoints: (result.endpoints ?? []).map { e in
                Endpoint(name: shown(e.name), address: shown(e.url), reachable: e.reachable, server: e.server.map(shown),
                         runnerVersion: e.runner_version.map(shown), model: e.resident_model.map(shown))
            }, roleLines: (result.local_override?.lines ?? []) + (result.roles?.lines ?? []).map {
                (result.local_override?.takesPrimary == true && $0.hasPrefix("Primary:") ? "Saved roles · " : "") + shown($0)
            }, socket: result.socket.flatMap(socketPath)))
    }

    // The answer as the control plane writes it. Its names are the contract's, and what this Dojo does not
    // show, or a later version adds, is passed over.
    private struct Envelope: Decodable {
        let schema: String
        let ok: Bool
        let result: Result?
        let error: Refusal?

        struct Refusal: Decodable {
            let message: String
        }

        struct Result: Decodable {
            /// The answer has the field, be its value a supervisor or none.
            let namesSupervisor: Bool
            let supervisor: Supervisor?
            let instances: [Instance]?
            let endpoints: [Endpoint]?
            let local_override: RunnerOverride?
            let roles: Choices?
            let socket: String?

            enum Keys: String, CodingKey {
                case supervisor, instances, endpoints, roles, local_override, socket
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Keys.self)
                namesSupervisor = fields.contains(.supervisor)
                supervisor = try fields.decodeIfPresent(Supervisor.self, forKey: .supervisor)
                instances = try fields.decodeIfPresent([Instance].self, forKey: .instances)
                endpoints = try fields.decodeIfPresent([Endpoint].self, forKey: .endpoints)
                local_override = try fields.decodeIfPresent(RunnerOverride.self, forKey: .local_override)
                roles = try fields.decodeIfPresent(Choices.self, forKey: .roles)
                socket = try? fields.decodeIfPresent(String.self, forKey: .socket)
            }
        }

        struct Supervisor: Decodable {
            let version: String
            let pid: Int
            let started_at: String
            let warnings: [String]?
        }

        struct Choices: Decodable {
            struct Binding: Decodable {
                let profile_id: String?
                let endpoint_id: String?
                var name: String? { profile_id ?? endpoint_id }
            }
            struct Targets: Decodable {
                let primary: Binding?
                let helper: Binding?
            }
            struct Defaults: Decodable {
                let pi: String
                let deshi: String
            }
            let roles: Targets?
            let harness_roles: Defaults?
            let error: Refusal?
            var lines: [String] {
                if let error { return ["Cannot read roles: \(error.message)"] }
                guard let roles, let defaults = harness_roles else { return [] }
                return ["Primary: \(roles.primary?.name ?? "not set")    Helper: \(roles.helper?.name ?? "uses Primary")",
                        "Pi: \(defaults.pi)    Deshi: \(defaults.deshi)"]
            }
        }

        struct Instance: Decodable {
            struct Pause: Decodable {
                struct Release: Decodable { let message: String }
                let release: Release?
            }
            let pause: Pause?
            let name: String
            let state: String
            let started_by: String
            let profile: String?
            let `override`: RunnerOverride?
            let resident_model: String?
            let url_here: String?
            let runner_version: String?
            let warnings: [String]?
            let failure: Refusal?
        }

        struct Endpoint: Decodable {
            let name: String
            let url: String
            let reachable: Bool
            let server: String?
            let runner_version: String?
            let resident_model: String?
        }
    }

    /// A socket path as the look gave it, when it can be one: absolute, short enough for a socket address, with no
    /// control character.
    static func socketPath(_ path: String) -> String? {
        guard path.hasPrefix("/"), path.utf8.count < 104, path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return path
    }

    // MARK: what may be shown

    private static let userInAddress = try! NSRegularExpression(pattern: #"(?i)(\b[a-z][a-z0-9+.\-]{1,20}://)[^\s/@?#]+@"#)
    private static let secretInQuery = try! NSRegularExpression(
        pattern: #"(?i)([?&][a-z0-9_.\-]*(?:key|token|secret|password|passwd|auth|signature|sig)[a-z0-9_.\-]*=)[^&\s#]+"#)

    /// A string from the answer, as it may be shown: one row, of a length a row can have, and with no
    /// credentials. Whatever stands before the `@` of an address is taken out whole, the name with the
    /// password: a token is often given as the name alone. So is the value of a query's key that says what it
    /// holds. Then the bus's own rules for secrets, which know the shapes of keys and tokens.
    public static func shown(_ text: String) -> String {
        let out = displayText(text).split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return out.count > shownMax ? String(out.prefix(shownMax)) + " ..." : out
    }

    /// Keep significant spaces in a path or argument. The caller bounds its length.
    static func displayText(_ text: String) -> String {
        var out = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        for (regex, with) in [(userInAddress, "$1[redacted: credentials]@"), (secretInQuery, "$1[redacted: secret]")] {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: with)
        }
        return Redact.apply(out, tokens: []).text
    }

    // MARK: the tab's text

    /// The rows of the Runner tab for what a look found. The same on every system: a shell only draws them.
    public static func lines(_ seen: Seen) -> [Line] {
        switch seen {
        case .notUsed(let why):
            return [Line("The Runner control program is not used: \(why).", warns: true), Line(nothingDone)]
        case .silent(let seconds):
            return [Line("The Runner control program did not answer in \(seconds) seconds, and was ended.", warns: true), Line(nothingDone)]
        case .unreadable(let why):
            return [Line("The Runner control program cannot be read: \(why).", warns: true), Line(nothingDone)]
        case .refused(let why):
            return [Line("The Runner control program cannot say what runs: \(why)", warns: true), Line(nothingDone)]
        case .noSupervisor:
            return [Line("No Runner supervisor runs, so nothing is managed here."), Line(nothingDone)]
        case .status(let status):
            let s = status.supervisor
            var rows = [Line("Runner supervisor \(s.version), process \(s.pid), running since \(s.startedAt).")]
            rows += status.roleLines.map { Line($0) }
            rows += s.warnings.map { Line("Supervisor warning: \($0).", warns: true) }
            rows.append(Line(status.instances.isEmpty ? "It manages no Runner." : "Runners it manages: \(status.instances.count)."))
            for i in status.instances {
                var parts = [i.state]
                if let model = i.model { parts.append("model \(model)") }
                if let profile = i.profile { parts.append("profile \(profile)") }
                if let address = i.address { parts.append(address) }
                if let version = i.runnerVersion { parts.append("Runner \(version)") }
                parts.append(startedBy(i.startedBy))
                rows.append(Line("\(i.name): \(parts.joined(separator: ", "))."))
                if let release = i.release { rows.append(Line(release)) }
                if let failure = i.failure { rows.append(Line("\(i.name) failed: \(failure)", warns: true)) }
                rows += i.warnings.map { Line("\(i.name) warning: \($0).", warns: true) }
            }
            if !status.endpoints.isEmpty { rows.append(Line("Servers it watches and did not start: \(status.endpoints.count).")) }
            for e in status.endpoints {
                var parts = [e.address, e.reachable ? "answers" : "does not answer"]
                if let server = e.server { parts.append(e.runnerVersion.map { "\(server) \($0)" } ?? server) }
                if let model = e.model { parts.append("model \(model)") }
                rows.append(Line("\(e.name): \(parts.joined(separator: ", ")).", warns: !e.reachable))
            }
            rows.append(Line(nothingDone))
            return rows
        }
    }

    /// Said on every tab: what the look did, so that nobody has to wonder whether opening the tab started something.
    static let nothingDone = "This status check started and changed nothing."

    private static func startedBy(_ who: String) -> String {
        switch who {
        case "desktop": return "started by the Dojo app"
        case "cli": return "started from a command line"
        default: return "started by \(who)"
        }
    }

    /// The rows as one text, for a shell that shows them in one piece.
    public static func text(_ seen: Seen) -> String {
        lines(seen).map(\.text).joined(separator: "\n")
    }
}

/// The Runner tab as a window keeps it: its rows, and the one look that may be under way. The same for
/// both shells, which only draw `rows` and say when the tab is opened, Refresh is pressed, or the window closes.
///
/// Nothing asks until `look` is called: no timer does, and making this object asks nothing. While a look is
/// under way a second one is not started. A look that is given up ends the program it asked.
@MainActor
public final class RunnerTab {
    /// What the tab shows now.
    public private(set) var rows: [RunnerControl.Line] = []
    /// A look is under way.
    public private(set) var looking = false
    /// Called after `rows` or `looking` changed, for a shell to draw them.
    public var onChange: (() -> Void)?
    /// Called after the card at the top changed (`localView`): often, with each reading, so a shell redraws the card
    /// alone and leaves the rows below, and what is typed there, as they are. Without it, `onChange` is called.
    public var onLocalChange: (() -> Void)?

    /// The program the control program stands beside: this app's own.
    private let program: URL
    private let roles: RunnerRoles?
    public private(set) var groups: [RunnerRoles.Group] = []
    private var monitoring: Task<Void, Never>?
    public var canManage: Bool { roles != nil }
    private let timeout: TimeInterval
    private var task: Task<Void, Never>?
    /// The card at the top of the tab: memory, models, context and preview.
    var local = RunnerLocal()
    /// The card as a shell draws it. Without a controller to manage, it has no buttons.
    public var localView: RunnerLocalView { local.view(controls: roles != nil) }

    private func localChanged() { (onLocalChange ?? onChange)?() }
    private var localReadings: Task<Void, Never>?
    private var localTask: Task<Void, Never>?
    private let cudaFile: URL?
    private var inventoryTask: Task<Void, Never>?
    private struct DownloadPlan {
        let request: RunnerDownload
        let context: RunnerLocal.Context
        let extended: Bool
    }
    private var plans: [String: DownloadPlan] = [:]
    private var focusDownload: String?
    private var downloadIDs: [String: String] = [:]
    private var catalogTask: Task<Void, Never>?
    private var checkTask: Task<Void, Never>?

    /// The tab for the control program beside `program`. Nil where nothing has its name: then a window has no
    /// such tab. `timeout` is for a test.
    public init?(beside program: URL?, timeout: TimeInterval = RunnerControl.timeout, roles: RunnerRoles? = nil, preferences: StatePaths? = nil) {
        guard let program, RunnerControl.helper(beside: program) != nil else { return nil }
        cudaFile = preferences?.root.appendingPathComponent("runner-cuda")
        if let cudaFile { local.cudaEnabled = (try? String(contentsOf: cudaFile, encoding: .utf8)) == "on" }
        self.roles = roles
        self.program = program
        self.timeout = timeout
    }

    /// One look, and its rows when the answer is there.
    ///
    /// Which program is asked is found out here, before every call, and not when the tab was made: a file
    /// that was fit to run then can have been replaced by a link since, and a link is never run.
    public func look() {
        guard !looking else { return }
        local.transportNote = nil
        task?.cancel()
        stopMonitoring()
        groups = []
        switch RunnerControl.helper(beside: program) {
        case nil:
            let gone = program.deletingLastPathComponent().appendingPathComponent(RunnerControl.helperName).path
            set(RunnerControl.lines(.notUsed("\(gone) is no longer beside this Dojo")), looking: false)
        case .failure(let why)?:
            set(RunnerControl.lines(.notUsed(why)), looking: false)
        case .success(let helper)?:
            set([RunnerControl.Line("Asking the Runner control program.")], looking: true)
            stopLocalReadings()
            task = Task { [weak self, timeout] in
                let seen = await RunnerControl.look(helper: helper, timeout: timeout)
                guard let self else { return }
                // Given up: nobody is to be told, but the next look may start.
                if Task.isCancelled {
                    self.looking = false
                } else {
                    self.readMemory(after: seen, helper: helper)
                    self.set(RunnerControl.lines(seen), looking: false)
                }
            }
        }
    }

    /// One explicit click. A stale selection cannot be applied to a different instance.
    public func manage(group: Int = -1, action: Int = -1, values: [String: String] = [:]) {
        guard !looking, let roles else { return }
        let choice: RunnerRoles.Control?
        let form = groups.indices.contains(group) ? groups[group].form?.filled(values) : nil
        if group == -1 && action == -1 { choice = nil }
        else {
            guard groups.indices.contains(group), groups[group].actions.indices.contains(action) else { return }
            choice = groups[group].actions[action]
        }
        task?.cancel()
        stopMonitoring()
        if choice?.op == "live", let stream = roles.readings() {
            groups = [RunnerRoles.Group("Waiting for the first readings…")]
            set([], looking: false)
            monitoring = Task { [weak self] in
                do {
                    for try await snapshot in stream {
                        guard !Task.isCancelled, self != nil else { return }
                        let rows = snapshot.rows(at: Date())
                        if self?.groups != rows {
                            self?.groups = rows
                            self?.set([], looking: false)
                        }
                        try await Task.sleep(nanoseconds: 250_000_000)
                    }
                } catch {}
                if !Task.isCancelled {
                    self?.groups = [.init("Readings stopped. Refresh server settings to reconnect.")]
                    self?.set([], looking: false)
                }
            }
            return
        }
        if roles.waitingForTurn(choice) {
            let note = choice?.op == "moveAll" ? "Reconnecting one pane at a time. Stay cancels the remaining moves."
                : "Reconnecting after this turn. Stay cancels the move."
            groups = [.init(note, [.init("Stay", "cancelEdit")])]
            set([], looking: false)
        } else {
            groups = []
            set([RunnerControl.Line("Contacting the local supervisor…")], looking: true)
        }
        task = Task { [weak self] in
            let groups = await roles.manage(choice, form: form)
            guard let self else { return }
            if Task.isCancelled { return }
            self.groups = groups
            self.set([], looking: false)
        }
    }

    /// The tab's Start Primary: one explicit click, through the controller. What it did, or how to set Primary up,
    /// comes back as the Manage rows.
    public func startPrimary() {
        guard !looking, let roles else { return }
        task?.cancel()
        stopMonitoring()
        groups = []
        set([RunnerControl.Line("Starting Primary through the local supervisor…")], looking: true)
        task = Task { [weak self] in
            let groups = await roles.startPrimary()
            guard let self, !Task.isCancelled else { return }
            self.groups = groups
            if self.local.primary != nil, let primary = await roles.localPrimary() { self.local.primary = primary }
            self.set([], looking: false)
        }
    }

    /// The window closes: a look that is under way is given up, and the program it asked is ended.
    public func giveUp() {
        stopMonitoring()
        task?.cancel()
        task = nil
        localTask?.cancel()
        cancelCatalog()
        local.listing = false
        checkTask?.cancel()
        local.checkingAll = nil
    }

    // MARK: the card

    /// After a look, the memory figures, asking nothing that could start anything: with a supervisor, its readings
    /// on the socket the look named; with none, one reading by the control program, which starts nothing.
    private func readMemory(after seen: RunnerControl.Seen, helper: URL) {
        switch seen {
        case .status(let status):
            local.controllerRunning = true
            guard let socket = status.socket, let roles else {
                local.readings = .failed("the control program beside this Dojo does not say where its supervisor listens")
                return
            }
            local.readings = .asking
            if local.choices == nil { listModels(runningSocket: socket) }
            watchLocal(roles.passiveReadings(socket: socket), socket: socket)
        case .noSupervisor:
            local.pulls = []
            downloadIDs.removeAll()
            local.submitting.removeAll()
            local.indexing.removeAll()
            local.primary = nil
            local.controllerRunning = false
            local.readings = .asking
            localReadings = Task { [weak self, timeout] in
                let reply = await Launcher.invoke(helper: helper, words: ["machine", "--json"], timeout: timeout, answerMax: RunnerControl.answerMax)
                guard !Task.isCancelled, let self else { return }
                switch reply {
                case .response(let data, let exit):
                    switch RunnerLocal.machine(data, exit: exit) {
                    case .success(let machine): self.local.readings = .once(machine)
                    case .failure(let problem): self.local.readings = .failed(problem.why)
                    }
                case .silent(let seconds): self.local.readings = .failed("the control program did not answer in \(seconds) seconds")
                default: self.local.readings = .failed("the control program could not read the memory")
                }
                self.localChanged()
            }
        default:
            local.controllerRunning = nil
            local.readings = .none
        }
    }

    private func watchLocal(_ stream: AsyncThrowingStream<RunnerReadings, Error>, socket: String) {
        stopLocalReadings()
        local.readings = .asking
        localReadings = Task { [weak self] in
            do {
                for try await snapshot in stream {
                    guard !Task.isCancelled, let self else { return }
                    let old = self.local.transportServer?.condition.code
                    self.local.observe(snapshot)
                    self.followDownloads(snapshot.pulls, socket: socket)
                    if !self.local.transportBusy && old != self.local.transportServer?.condition.code { self.local.transportNote = nil }
                    self.localChanged()
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
            } catch {}
            guard !Task.isCancelled, let self else { return }
            self.local.readings = .failed("the supervisor's readings stopped. Refresh reads again")
            self.localChanged()
        }
    }

    private func stopLocalReadings() {
        inventoryTask?.cancel()
        inventoryTask = nil
        localReadings?.cancel()
        localReadings = nil
    }

    /// A press on one of the card's buttons, by its id.
    public func localAction(_ id: String) {
        guard roles != nil else { return }
        switch id {
        case "versions", "install":
            guard !looking, let roles, let choices = local.choices, choices.runner_version == nil else { return }
            let review = id == "versions"
            guard let request = review ? RunnerRoles.Control("Check latest", "version.check") : local.installer else { return }
            local.installer = nil
            local.receipt = [review ? "Checking the latest release…" : "Requesting installation…"]
            set([], looking: true)
            task = Task { [weak self] in
                let rows = await roles.manage(request)
                guard !Task.isCancelled, let self else { return }
                if review, let offer = rows.first(where: { $0.actions.contains { $0.op == "version.install" } }) {
                    self.local.installer = offer.actions.first { $0.op == "version.install" }
                    self.local.receipt = [offer.title]
                } else {
                    self.local.receipt = rows.prefix(2).map(\.title)
                    self.groups = rows
                }
                self.set([], looking: false)
            }
        case "retry":
            if let request = local.retryDownload, let plan = plans[request.model], plan.request == request {
                submit(plan)
            }
        case let key where key.hasPrefix("cancel:"):
            let operation = String(key.dropFirst(7))
            guard local.pulls.contains(where: { $0.operation_id == operation && !$0.finished }) else { return }
            Task { [weak self] in
                if let why = await self?.roles?.cancelDownload(operation) {
                    self?.local.downloadNotice = why
                    self?.localChanged()
                }
            }
        case "play", "pause": playback(id)
        case "confirmed":
            local.browser.confirmedOnly.toggle()
            localChanged()
        case "verifyCatalog":
            if !local.browser.extended { verify(local.candidates, batch: true) }
        case "checkOnline":
            if let item = local.onlineItem { verify([item], batch: false) }
        case "cancelCatalog": cancelCatalog(); localChanged()
        case "download": downloadSelected()
        case "cudaOn", "cudaOff":
            guard local.cudaChoice != nil else { return }
            let enabled = id == "cudaOn"
            do {
                if let cudaFile {
                    try FileManager.default.createDirectory(at: cudaFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try (enabled ? "on" : "off").write(to: cudaFile, atomically: true, encoding: .utf8)
                }
            } catch {
                local.receipt = ["Could not save the CUDA preference."]
                localChanged()
                return
            }
            cancelCatalog()
            local.setCUDA(enabled)
            if !local.browser.discover, let path = local.model, local.hasCUDAOption(path) || local.metadata[path] == nil { checkChoice() }
            else { localChanged() }
        case "list": listModels(useEarlier: local.choices?.earlier_runner != nil)
        case "check": checkChoice()
        case "checkAll": checkAll()
        case "stopChecks": stopChecks()
        case "save": saveChoice()
        case "run": saveChoice(startOnly: true)
        case "start": startChoice()
        default: break
        }
    }

    public func browse(_ key: String, _ id: String) {
        switch key {
        case "tab" where ["local", "discover"].contains(id):
            if id == "discover", local.choices == nil {
                local.receipt = ["Load local models to connect the controller before browsing."]
            }
            local.browser.discover = id == "discover" && local.choices != nil
            if local.browser.discover { focusDownload = nil }
        case "import": linkFile(id); return
        case "variant": chooseModel("hub:" + id); return
        case "search":
            guard local.browser.search != id else { return }
            local.browser.search = id
        case "onlineContext":
            guard let context = RunnerLocal.Context(id: id), let key = local.browser.selected else { return }
            local.browser.context = context
            let cap = local.browser.information[key]?.extendedAbove ?? Int.max
            local.browser.extended = (Int(id) ?? 0) > cap
            local.browser.invalidate()
        case "family" where RunnerBrowser.families.contains(id): local.browser.family = id
        case "order" where RunnerBrowser.orders.contains(id): local.browser.order = id
        default: return
        }
        cancelCatalog()
        if let selected = local.browser.selected, !local.candidates.contains(where: { $0.spec == selected }) {
            resetOnlineSelection()
        }
        local.browser.notice = nil
        localChanged()
    }

    private func resetOnlineSelection() {
        local.browser.selected = nil
        if local.browser.extended {
            local.browser.extended = false
            local.browser.context = .auto
            local.browser.invalidate()
        }
    }

    private func cancelCatalog() {
        catalogTask?.cancel()
        catalogTask = nil
        local.browser.progress = nil
    }

    private func verify(_ items: [RunnerCatalogModel], batch: Bool) {
        guard let roles, !items.isEmpty else { return }
        cancelCatalog()
        local.browser.notice = nil
        let browser = local.browser
        let cuda = local.cudaChoice == true
        local.browser.progress = "Checking headers"
        localChanged()
        catalogTask = Task { [weak self] in
            var fits = 0
            for (index, item) in items.enumerated() {
                guard !Task.isCancelled else { return }
                let result = await roles.verifyCatalog(item, browser: browser, cuda: cuda)
                guard !Task.isCancelled, let self else { return }
                self.local.browser.results[item.spec] = result
                if var info = result.preview?.metadata {
                    if browser.extended { info.extendedAbove = browser.information[item.spec]?.extendedAbove }
                    self.local.browser.information[item.spec] = info
                }
                if result.download != nil { fits += 1 }
                self.local.browser.progress = "\(index + 1) of \(items.count)"
                if !batch, self.local.browser.selected == item.spec {
                    self.local.browser.notice = RunnerControl.shown(item.spec) + " · " + result.detail
                }
                self.localChanged()
            }
            guard let self, !Task.isCancelled else { return }
            self.local.browser.progress = nil
            if batch { self.local.browser.notice = "\(fits) of \(items.count) checked models have a verified fit." }
            self.localChanged()
        }
    }

    private func downloadSelected() {
        guard let key = local.browser.selected, let request = local.browser.results[key]?.download,
              local.candidates.contains(where: { $0.spec == key && $0.files == request.files }),
              local.browser.progress == nil else { return }
        submit(DownloadPlan(request: request, context: local.browser.context, extended: local.browser.extended))
    }

    private func submit(_ plan: DownloadPlan) {
        let request = plan.request
        let key = request.model
        guard let roles, !local.downloading.contains(key) else { return }
        plans[key] = plan
        focusDownload = key
        resetOnlineSelection()
        local.browser.discover = false
        local.browser.search = ""
        local.browser.family = "All"
        local.browser.notice = nil
        local.retryDownload = nil
        local.downloadNotice = nil
        local.submitting.insert(key)
        localChanged()
        // Once submitted, a change of filter or a new header check must not
        // discard the acknowledgment. The watch can arrive before it.
        Task { [weak self] in
            let result = await roles.requestDownload(request)
            guard let self else { return }
            switch result {
            case .success(let id):
                if self.local.pulls.contains(where: { $0.operation_id == id }) {
                    self.local.submitting.remove(key)
                } else {
                    self.downloadIDs[id] = key
                }
            case .failure(let why):
                self.local.submitting.remove(key)
                self.local.downloadNotice = why
                self.local.retryDownload = request
            }
            self.localChanged()
        }
    }

    /// The watch initially includes recent history. Fold it by operation ID,
    /// including transfers that finished while the tab was hidden.
    private func followDownloads(_ pulls: [RunnerOperation], socket: String) {
        let finished = Set(local.pulls.filter(\.finished).map(\.operation_id))
        let previous = local.downloading
        local.pulls = pulls
        // The tab may have closed between the last byte and the inventory reply.
        var refresh = inventoryTask == nil && !local.indexing.isEmpty
        for op in pulls {
            if let key = downloadIDs.removeValue(forKey: op.operation_id) { local.submitting.remove(key) }
            guard op.finished, !finished.contains(op.operation_id), let key = op.target else { continue }
            let name = RunnerControl.shown(key)
            if op.phase == "done" {
                if previous.contains(key) {
                    let check = op.result?.check == "sha256" ? "Checksum verified" : "Checksum unavailable"
                    local.downloadNotice = "Downloaded " + name + ". " + check + "."
                }
                if previous.contains(key) || (local.choices != nil && !local.listing) {
                    local.indexing.insert(key)
                    refresh = true
                }
            } else if previous.contains(key) {
                let reason = op.error?.message ?? op.phase
                local.downloadNotice = name + " · " + RunnerControl.shown(reason)
                local.retryDownload = plans[key]?.request
            }
        }
        guard refresh, let roles else { return }
        // Only refresh the inventory. Keep the current choice, fit, sort,
        // catalogue filter and any other active download intact.
        inventoryTask?.cancel()
        inventoryTask = Task { [weak self] in
            let result = await roles.listLocal(runningSocket: socket)
            guard !Task.isCancelled, let self else { return }
            self.inventoryTask = nil
            self.local.indexing.removeAll()
            if case .success(let listed) = result, let choices = RunnerLocal.decodeChoices(listed.choices) {
                self.local.choices = choices
                if let key = self.focusDownload, let plan = self.plans[key],
                   let op = self.local.pulls.last(where: { $0.target == key }), op.phase == "done",
                   op.result?.check == "sha256", op.result?.revision == plan.request.revision,
                   let path = op.result?.path, choices.models.contains(where: { $0.path == path && $0.complete }) {
                    self.focusDownload = nil
                    self.local.model = path
                    self.local.context = plan.context
                    self.local.extended = plan.extended ? .init(path: path, context: plan.context) : nil
                    self.local.receipt = []
                    self.checkChoice()
                }
            } else {
                self.local.downloadNotice = "Download finished. Refresh local models to see the file."
            }
            self.localChanged()
        }
    }

    private func playback(_ id: String) {
        guard let roles, !looking, local.playback.contains(where: { $0.id == id && $0.enabled }) else { return }
        let server = local.transportServer
        let op = id == "play" ? "instance.resume" : "instance." + id
        let start = id == "play" && server?.condition.code != "paused"
        let instance = server?.instance_id
        guard start || instance != nil else { return }
        local.transportBusy = true
        local.transportNote = id == "play" ? "Starting…" : "Waiting for active work to finish…"
        set([], looking: true)
        task = Task { [weak self] in
            let rows: [RunnerRoles.Group]
            if !start, let instance {
                rows = await roles.manage(.init(id, op, ["instance_id": instance]))
            } else {
                rows = await roles.startPrimary()
            }
            guard let self, !Task.isCancelled else { return }
            if let primary = await roles.localPrimary() { self.local.primary = primary }
            guard !Task.isCancelled else { return }
            self.local.transportBusy = false
            self.local.transportNote = rows.first?.title
            self.set([], looking: false)
            if case .live = self.local.readings { return }
            self.look()
        }
    }

    /// The owner chose a model in the list: Runner's fit is asked about it at the context shown.
    public func chooseModel(_ path: String) {
        if path.hasPrefix("hub:") {
            guard let item = local.candidates.first(where: { "hub:" + $0.spec == path }) else { return }
            cancelCatalog()
            if item.spec != local.browser.selected { resetOnlineSelection() }
            local.browser.selected = item.spec
            local.browser.notice = nil
            localChanged()
            return
        }
        guard local.choices?.models.contains(where: { $0.path == path }) == true else { return }
        focusDownload = nil
        local.model = path
        local.linkNotice = nil
        if local.extended != nil || local.extendedChoice(path: path, context: local.context) { local.selectContext(.auto) }
        local.receipt = []
        checkChoice()
    }

    /// The owner chose a context: Runner's fit is asked about the model at it.
    public func chooseContext(_ id: String) {
        guard let context = RunnerLocal.Context(id: id), context != local.context else { return }
        focusDownload = nil
        local.selectContext(context)
        checkChoice()
    }

    static func sameFile(_ a: String, _ b: String) -> Bool {
        a == b || (a.hasPrefix("/") && b.hasPrefix("/") &&
            URL(fileURLWithPath: a).resolvingSymlinksInPath() == URL(fileURLWithPath: b).resolvingSymlinksInPath())
    }

    static func validModelFile(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.lowercased().hasSuffix(".gguf") else { return false }
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    static func linkProblem(_ reply: Checked<Data>, path: String) -> String? {
        switch reply {
        case .failure(let why): return why
        case .success(let data):
            guard let preview = RunnerLocal.decodePreview(data) else { return "Runner returned an invalid fit report." }
            guard preview.fit?.model != nil else {
                return preview.missing.first?.message ?? preview.fit?.refusal?.message ?? "Runner could not read the GGUF metadata."
            }
            guard let asked = preview.question?.model_path, sameFile(asked, path),
                  preview.fit?.path.map({ sameFile($0, path) }) != false else {
                return "Runner did not verify the selected file path."
            }
            return nil
        }
    }

    /// Link a file in place. A file picker never moves or copies weights.
    private func linkFile(_ path: String) {
        guard let roles else { return }
        guard !local.listing else {
            local.linkNotice = "Wait for the local model list to finish updating, then try again."
            localChanged()
            return
        }
        guard Self.validModelFile(path) else {
            local.linkNotice = "Choose a regular local GGUF file."
            localChanged()
            return
        }
        // Reuse a saved profile even if the last scan marked its files missing.
        // Cache entries without a profile still need registration.
        if local.choices?.models.contains(where: { !$0.profiles.isEmpty && Self.sameFile($0.path, path) }) == true {
            listModels(linked: path)
            return
        }
        guard let name = local.profileName(file: URL(fileURLWithPath: path).lastPathComponent, context: .auto) else {
            local.linkNotice = "Could not find an unused profile name for this file."
            localChanged()
            return
        }
        stopChecks()
        checkTask?.cancel()
        local.listing = true
        local.receipt = []
        local.linkNotice = "Checking local file…"
        localChanged()
        localTask = Task { [weak self] in
            guard let self else { return }
            let checked = await self.preview(.init(path: path, context: .auto), using: roles)
            guard !Task.isCancelled else { return }
            if let why = Self.linkProblem(checked, path: path) {
                self.local.listing = false
                self.local.linkNotice = "No profile was saved. " + why
                self.localChanged()
                return
            }
            let result = await roles.saveLocal(reuse: nil, checked: nil, newName: name, path: path, context: .auto,
                                               revision: 0, cudaOptIn: self.local.usesCUDA(path), use: .link)
            guard !Task.isCancelled else { return }
            self.local.listing = false
            switch result {
            case .success:
                self.listModels(linked: path)
            case .failure(let why):
                self.local.linkNotice = "Could not link the GGUF. " + why
                self.localChanged()
            }
        }
    }

    private func listModels(runningSocket: String? = nil, linked: String? = nil, useEarlier: Bool = false) {
        guard let roles, !local.listing else { return }
        stopChecks()
        checkTask?.cancel()
        local.check = .none
        local.receipt = []
        local.linkNotice = linked == nil ? nil : "Refreshing local models…"
        local.verdicts.removeAll()
        cancelCatalog()
        local.browser = RunnerBrowser()
        local.installer = nil
        local.listing = true
        local.listProblem = nil
        localChanged()
        localTask = Task { [weak self] in
            let listed = await roles.listLocal(runningSocket: runningSocket, useEarlier: useEarlier)
            guard let self, !Task.isCancelled else { return }
            self.local.listing = false
            switch listed {
            case .success(let answer):
                guard let choices = RunnerLocal.decodeChoices(answer.choices) else {
                    self.local.listProblem = "The local controller's model list is not in the form this Dojo reads."
                    break
                }
                // An explicit list can start a controller or replace a dead socket.
                // Keep the controls and readings on that same controller, unless hidden.
                if runningSocket == nil, self.localReadings != nil, let socket = roles.connectedSocket, let stream = roles.readings() {
                    self.local.controllerRunning = true
                    self.watchLocal(stream, socket: socket)
                }
                self.local.choices = choices
                self.local.primary = answer.primary
                self.local.metadata.removeAll()
                if !choices.models.contains(where: { $0.path == self.local.model }) {
                    // Primary's model is shown first; then the first complete one. No fit is asked for it.
                    let primary = answer.primary.profile.flatMap { id in choices.profiles.first { $0.profile_id == id } }
                    let path = (answer.primary.localFile ?? primary?.path).flatMap { p in choices.models.first { $0.path == p }?.path }
                    self.local.model = path ?? choices.models.first { $0.complete }?.path ?? choices.models.first?.path
                    self.local.context = path != nil ? (primary?.context ?? .auto) : .auto
                    self.local.extended = nil
                    if let path, primary?.path == path, primary?.qwen4_extended_context == true {
                        self.local.extended = .init(path: path, context: self.local.context)
                    }
                    self.local.check = .none
                }
                if let linked { self.selectLinkedFile(linked, in: choices) }
            case .failure(let why):
                self.local.listProblem = why
            }
            if linked != nil, let problem = self.local.listProblem {
                self.local.linkNotice = "Could not refresh local models. " + problem
            }
            self.localChanged()
        }
    }

    private func selectLinkedFile(_ path: String, in choices: RunnerLocal.Choices) {
        // The controller groups aliases of the same file under one inventory path.
        guard let entry = choices.models.first(where: { Self.sameFile($0.path, path) }) else {
            local.linkNotice = "The selected GGUF was not found after refreshing local models."
            return
        }
        focusDownload = nil
        local.model = entry.path
        local.selectContext(.auto)
        guard !entry.profiles.isEmpty else {
            local.linkNotice = "The file is in the cache, but no saved profile was found. Try linking it again."
            return
        }
        guard entry.complete else {
            local.linkNotice = "Files are still missing. Check that all GGUF parts are together."
            return
        }
        local.linkNotice = "Linked in place. Default unchanged."
        checkChoice()
    }

    /// A renamed file can first reveal its architecture in the fit reply.
    /// Discard the first estimate if discovering it changes the device plan.
    private func preview(_ asked: RunnerLocal.Asked, using roles: RunnerRoles) async -> Checked<Data> {
        let path = asked.path
        let cuda = local.usesCUDA(path)
        let reply = await roles.previewLocal(local.question(path: path, context: asked.context))
        guard !Task.isCancelled, case .success(let data) = reply,
              let fit = RunnerLocal.decodePreview(data), fit.fit?.model != nil,
              [fit.question?.model_path, fit.fit?.path].compactMap({ $0 }).allSatisfy({ Self.sameFile($0, path) }) else { return reply }
        local.remember(fit, for: path)
        if cuda == local.usesCUDA(path) || fit.question?.inkling2_cuda == local.usesCUDA(path) { return reply }
        return await roles.previewLocal(local.question(path: path, context: asked.context))
    }

    private func checkChoice() {
        guard let roles, let path = local.model, local.selectedModel?.complete == true else { localChanged(); return }
        stopChecks()
        checkTask?.cancel()
        let asked = RunnerLocal.Asked(path: path, context: local.context)
        if asked.context == .auto { local.verdicts[path] = nil }
        local.check = .checking(asked)
        localChanged()
        checkTask = Task { [weak self] in
            guard let answer = await self?.preview(asked, using: roles), let self, !Task.isCancelled else { return }
            self.local.receive(answer, for: asked)
            self.localChanged()
        }
    }

    /// Check fits: every complete model at Auto, one after another, until done or stopped.
    private func checkAll() {
        guard let roles, let models = local.choices?.models.filter(\.complete), !models.isEmpty, local.checkingAll == nil else { return }
        checkTask?.cancel()
        local.beginAnalysis()
        local.checkingAll = (0, models.count)
        localChanged()
        localTask = Task { [weak self] in
            for (n, model) in models.enumerated() {
                let asked = RunnerLocal.Asked(path: model.path, context: .auto)
                guard let answer = await self?.preview(asked, using: roles), let self, !Task.isCancelled else { return }
                self.local.receive(answer, for: asked)
                self.local.checkingAll = (n + 1, models.count)
                self.localChanged()
            }
            self?.local.checkingAll = nil
            self?.localChanged()
        }
    }

    private func stopChecks() {
        guard local.checkingAll != nil else { return }
        localTask?.cancel()
        local.checkingAll = nil
        localChanged()
    }

    private func saveChoice(startOnly: Bool = false) {
        if startOnly && !local.actions().contains(where: { $0.id == "run" && $0.enabled }) { return }
        guard let roles, let model = local.selectedModel, model.complete, let revision = local.primary?.revision,
              local.primary?.elsewhere == nil else { return }
        // What is saved is the choice whose fit was checked, as it was checked.
        guard local.saveRefusal() == nil else { return }
        let reuse = local.reusableProfile()
        let checked = local.checkedRevision
        let name = reuse == nil ? local.newProfileName() : nil
        guard reuse != nil || name != nil else { return }
        let context = local.context
        let cuda = local.usesCUDA(model.path)
        let extended = local.extended == RunnerLocal.Asked(path: model.path, context: context)
        local.receipt = ["Saving…"]
        localChanged()
        localTask = Task { [weak self] in
            let saved = await roles.saveLocal(reuse: reuse, checked: checked, newName: name, path: model.path, context: context,
                                              revision: revision, cudaOptIn: cuda, extendedContext: extended, use: startOnly ? .run : .primary)
            guard let self, !Task.isCancelled else { return }
            switch saved {
            case .success(let id):
                self.local.receipt = startOnly ? ["Starting " + id + ". Default unchanged."] : [(reuse == nil ? "Saved profile " + id + " and made it Primary" : "Made profile " + id + " Primary")
                                      + " for new panes. Nothing was started."]
                if case .success(let answer) = await roles.listLocal(), let choices = RunnerLocal.decodeChoices(answer.choices) {
                    guard !Task.isCancelled else { return }
                    self.local.choices = choices
                    self.local.primary = answer.primary
                    // A file preview has no saved revision. Check the new profile before offering Start.
                    if reuse == nil, self.local.model == model.path, self.local.context == context,
                       self.local.choiceIsPrimary, self.local.reusableProfile() == id {
                        self.checkChoice()
                        return
                    }
                }
            case .failure(let why):
                self.local.receipt = ["Not saved: " + why]
            }
            self.localChanged()
        }
    }

    /// The card's Start Primary: the checked choice, which is Primary's own profile, and nothing else.
    private func startChoice() {
        guard let roles, local.choiceIsPrimary, local.saveRefusal() == nil, let profile = local.reusableProfile() else { return }
        let checked = local.checkedRevision
        local.receipt = ["Starting…"]
        localChanged()
        localTask = Task { [weak self] in
            let started = await roles.startLocal(profile: profile, checked: checked)
            guard let self, !Task.isCancelled else { return }
            switch started {
            case .success(let words): self.local.receipt = [words]
            case .failure(let why): self.local.receipt = ["Not started: " + why]
            }
            if let primary = await roles.localPrimary() { self.local.primary = primary }
            self.localChanged()
        }
    }

    public func stopMonitoring() {
        stopLocalReadings()
        guard let monitoring else { return }
        self.monitoring = nil
        monitoring.cancel()
        groups = [.init("Readings paused. Refresh server settings to reconnect.")]
        set([], looking: false)
    }

    private func set(_ rows: [RunnerControl.Line], looking: Bool) {
        self.rows = rows
        self.looking = looking
        onChange?()
    }
}
