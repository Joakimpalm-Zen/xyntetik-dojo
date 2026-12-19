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
        switch await invoke(helper: helper, words: words, timeout: timeout) {
        case .response(let data, let exit): return read(data, exit: exit)
        case .failure(let why): return .unreadable(why)
        case .silent(let seconds): return .silent(seconds: seconds)
        }
    }

    enum Invocation: Sendable {
        case response(Data, Int32)
        case failure(String)
        case silent(Int)
    }

    static func invoke(helper: URL, words: [String], timeout: TimeInterval) async -> Invocation {
        let child: Launcher.Detached
        do {
            child = try Launcher.Detached(spawning: helper.path, words)
        } catch {
            return .failure("the control program could not be started")
        }
        return await withTaskCancellationHandler {
          await withCheckedContinuation { continuation in
            let answer = Launcher.Once(continuation)
            // Read on a thread of its own and timed on another, as the launcher's other questions are: a block
            // on a shared queue runs when the queue has a thread free, which can be after the limit.
            Thread.detachNewThread {
                var data = Data()
                while data.count <= answerMax {
                    let more = child.output.availableData
                    if more.isEmpty { break }
                    data.append(more)
                }
                if data.count > answerMax {
                    answer.give(.failure("the control program's answer is longer than this Dojo reads"))
                    child.stop()
                    return
                }
                child.outputEnded()
                answer.give(.response(data, child.exitCode()))
            }
            child.ifStillThere(after: timeout) { child in
                // Answered first, so that this is the answer, and not how the ended program looks.
                answer.give(.silent(Int(timeout.rounded(.up))))
                child.stop()
            }
          }
        } onCancel: {
            // Its output ends with it, so whoever reads it answers, to nobody who still listens.
            child.stop()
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
            }))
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

            enum Keys: String, CodingKey {
                case supervisor, instances, endpoints, roles, local_override
            }

            init(from decoder: Decoder) throws {
                let fields = try decoder.container(keyedBy: Keys.self)
                namesSupervisor = fields.contains(.supervisor)
                supervisor = try fields.decodeIfPresent(Supervisor.self, forKey: .supervisor)
                instances = try fields.decodeIfPresent([Instance].self, forKey: .instances)
                endpoints = try fields.decodeIfPresent([Endpoint].self, forKey: .endpoints)
                local_override = try fields.decodeIfPresent(RunnerOverride.self, forKey: .local_override)
                roles = try fields.decodeIfPresent(Choices.self, forKey: .roles)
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

    // MARK: what may be shown

    private static let userInAddress = try! NSRegularExpression(pattern: #"(?i)(\b[a-z][a-z0-9+.\-]{1,20}://)[^\s/@?#]+@"#)
    private static let secretInQuery = try! NSRegularExpression(
        pattern: #"(?i)([?&][a-z0-9_.\-]*(?:key|token|secret|password|passwd|auth|signature|sig)[a-z0-9_.\-]*=)[^&\s#]+"#)

    /// A string from the answer, as it may be shown: one row, of a length a row can have, and with no
    /// credentials. Whatever stands before the `@` of an address is taken out whole, the name with the
    /// password: a token is often given as the name alone. So is the value of a query's key that says what it
    /// holds. Then the bus's own rules for secrets, which know the shapes of keys and tokens.
    public static func shown(_ text: String) -> String {
        var out = String(text.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : Character($0) })
        for (regex, with) in [(userInAddress, "$1[redacted: credentials]@"), (secretInQuery, "$1[redacted: secret]")] {
            out = regex.stringByReplacingMatches(in: out, range: NSRange(location: 0, length: (out as NSString).length), withTemplate: with)
        }
        out = Redact.apply(out, tokens: []).text
        out = out.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return out.count > shownMax ? String(out.prefix(shownMax)) + " ..." : out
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

    /// The program the control program stands beside: this app's own.
    private let program: URL
    private let roles: RunnerRoles?
    public private(set) var groups: [RunnerRoles.Group] = []
    private var monitoring: Task<Void, Never>?
    public var canManage: Bool { roles != nil }
    private let timeout: TimeInterval
    private var task: Task<Void, Never>?

    /// The tab for the control program beside `program`. Nil where nothing has its name: then a window has no
    /// such tab. `timeout` is for a test.
    public init?(beside program: URL?, timeout: TimeInterval = RunnerControl.timeout, roles: RunnerRoles? = nil) {
        guard let program, RunnerControl.helper(beside: program) != nil else { return nil }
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
            task = Task { [weak self, timeout] in
                let seen = await RunnerControl.look(helper: helper, timeout: timeout)
                guard let self else { return }
                // Given up: nobody is to be told, but the next look may start.
                if Task.isCancelled {
                    self.looking = false
                } else {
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
                    self?.groups = [.init("Readings stopped. Update controls to reconnect.")]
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
            self.set([], looking: false)
        }
    }

    /// The window closes: a look that is under way is given up, and the program it asked is ended.
    public func giveUp() {
        stopMonitoring()
        task?.cancel()
        task = nil
    }

    public func stopMonitoring() {
        guard let monitoring else { return }
        self.monitoring = nil
        monitoring.cancel()
        groups = [.init("Readings paused. Update controls to reconnect.")]
        set([], looking: false)
    }

    private func set(_ rows: [RunnerControl.Line], looking: Bool) {
        self.rows = rows
        self.looking = looking
        onChange?()
    }
}
