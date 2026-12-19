#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation

/// A plan whose folder is on another machine: `ssh://[user@]host[:port]/path/to/plan`, with
/// `?bocka=/path/to/bocka` when the command there is not on a login's PATH.
///
/// A plan folder is opened only by the machine whose disk holds it. A mount of it on another machine
/// goes through that machine's file cache, which can show another file's bytes under a name, so a
/// client never reads or writes the files: it asks the host, over the system's own ssh.
public struct RemotePlan: Equatable, Sendable {
    public static let scheme = "ssh://"

    public var user: String?
    public var host: String
    public var port: Int?
    /// The plan folder, as the host names it.
    public var path: String
    /// The host's bocka, when it is named.
    public var command: String?

    public static func isRemote(_ text: String) -> Bool { text.hasPrefix(scheme) }

    /// Refuses anything that could be read as an option of ssh or as more than a name by the host's
    /// shell: the user, the host and the command are the only parts that reach a command line.
    public init(_ text: String) throws {
        guard RemotePlan.isRemote(text), let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty else {
            throw StoreError("not a plan on another machine: \(text). The form is ssh://user@host/path/to/plan")
        }
        func plain(_ value: String, _ more: String) -> Bool {
            !value.isEmpty && !value.hasPrefix("-") && value.unicodeScalars.allSatisfy { scalar in
                scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || more.unicodeScalars.contains(scalar))
            }
        }
        guard plain(host, ".-") else { throw StoreError("refused: \(host) is not a host name Bocka passes to ssh") }
        if let user = parts.user, !plain(user, "._-") { throw StoreError("refused: \(user) is not a user name Bocka passes to ssh") }
        guard parts.password == nil, parts.fragment == nil else { throw StoreError("refused: a password or a fragment in \(text)") }
        let path = parts.path
        guard path.hasPrefix("/"), path.count > 1, !path.unicodeScalars.contains(where: { $0 == "\n" || $0 == "\r" }) else {
            throw StoreError("refused: the plan folder in \(text) must be a full path, as ssh://host/path/to/plan")
        }
        var command: String?
        for item in parts.queryItems ?? [] {
            guard item.name == "bocka", let value = item.value, value.hasPrefix("/"), plain(String(value.dropFirst()), "._/+-") else {
                throw StoreError("refused: the only addition is ?bocka=/full/path/to/bocka, of letters, digits and . _ / + -")
            }
            command = value
        }
        self.user = parts.user
        self.host = host
        self.port = parts.port
        self.path = path
        self.command = command
    }

    /// The form `init` reads.
    public var text: String {
        var out = RemotePlan.scheme + (user.map { $0 + "@" } ?? "") + host + (port.map { ":\($0)" } ?? "") + path
        if let command { out += "?bocka=" + command }
        return out
    }

    /// Who ssh logs in as, and where.
    public var destination: String { (user.map { $0 + "@" } ?? "") + host }
}

/// One request to the host and its answer, each a line of JSON on the standard streams of
/// `bocka remote` there. Nothing of a request is ever on a command line.
public enum RemoteCall {
    public static let protocolNumber = 1

    public struct Request: Codable, Equatable, Sendable {
        public var `protocol`: Int
        /// `run`: a bocka command, with its arguments, on the plan. `token`, `manifest` and `read`:
        /// what a copy of the plan asks (`PlanHost`).
        public var `do`: String
        public var plan: String
        public var argv: [String]
        /// The name the change log gets when the arguments give none.
        public var actor: String?
        /// For `read`: the file, where to start and how many bytes at most.
        public var path: String?
        public var from: Int?
        public var count: Int?
        /// For `apply`: one operation of the mutation layer, from a window on a copy, and the sha256 of
        /// each file it was composed against.
        public var request: PlanRequest?
        public var based: [String: String]?

        public init(plan: String, argv: [String], actor: String?) {
            self.protocol = RemoteCall.protocolNumber
            self.do = "run"
            self.plan = plan
            self.argv = argv
            self.actor = actor
        }

        public init(plan: String, applying request: PlanRequest, based: [String: String], actor: String) {
            self.protocol = RemoteCall.protocolNumber
            self.do = "apply"
            self.plan = plan
            self.argv = []
            self.actor = actor
            self.request = request
            self.based = based
        }

        public init(plan: String, asking what: String, path: String? = nil, from: Int? = nil, count: Int? = nil) {
            self.protocol = RemoteCall.protocolNumber
            self.do = what
            self.plan = plan
            self.argv = []
            self.path = path
            self.from = from
            self.count = count
        }
    }

    public struct Answer: Codable, Equatable, Sendable {
        public var `protocol`: Int
        /// The command's exit code, or nil when the host did not run it.
        public var exit: Int32?
        public var out: String
        public var err: String
        /// Why the host did not run the request.
        public var refused: String?
        /// The answers to `token`, `manifest` (with `token`) and `read` (the bytes in base64, and the file's length).
        public var token: String?
        public var files: [ManifestEntry]?
        public var data: String?
        public var size: Int?
        /// The answer to `apply`: what the operation changed. A refusal of the mutation layer comes
        /// as `denied`, word for word, with nothing changed.
        public var change: ChangeSet?
        public var denied: String?

        public init(exit: Int32?, out: String = "", err: String = "", refused: String? = nil) {
            self.protocol = RemoteCall.protocolNumber
            self.exit = exit
            self.out = out
            self.err = err
            self.refused = refused
        }
    }

    /// What the host's shell is given: one fixed line. With no command named it is bocka from the
    /// PATH of a login without a terminal, else the place `make install-cli` puts it.
    public static func hostCommand(_ plan: RemotePlan) -> String {
        if let command = plan.command { return "exec \(command) remote" }
        return "command -v bocka >/dev/null 2>&1 && exec bocka remote; exec \"$HOME/.local/bin/bocka\" remote"
    }

    /// ssh's arguments. It never asks for a password, gives up on a host that does not answer, and
    /// shares one login among the commands of a minute (OpenSSH's own connection sharing, the socket
    /// in `sockets`), so a run of commands from an agent is one login in the host's record. A folder
    /// too deep for a socket gets no sharing, and every command logs in by itself.
    public static func sshArguments(_ plan: RemotePlan, sockets: URL?) -> [String] {
        var arguments = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10"]
        if let sockets, let socket = socketPath(for: plan, in: sockets) {
            // A percent sign in the folder's path would be read by ssh as one of its own tokens.
            arguments += ["-o", "ControlMaster=auto", "-o", "ControlPersist=60", "-o", "ControlPath=\(socket.replacingOccurrences(of: "%", with: "%%"))"]
        }
        if let port = plan.port { arguments += ["-p", String(port)] }
        return arguments + ["--", plan.destination, hostCommand(plan)]
    }

    /// The longest path a Unix socket may have, without its closing zero: the size of the system's
    /// sun_path less one.
    #if canImport(Darwin)
    static let socketPathLimit = 103
    #else
    static let socketPathLimit = 107
    #endif
    /// What ssh adds to the path while it makes the socket: a dot and sixteen characters, on a
    /// temporary name it then renames. The whole of that has to fit, not the name alone.
    static let sshTemporarySuffix = 17
    /// The socket's own name: sixteen hex digits from where the login goes.
    static let socketNameLength = 16

    /// The socket of the shared login to a plan's host, or nil when no path in `folder` can be one:
    /// the folder, a slash, the name and ssh's temporary suffix together must fit the system's limit.
    /// The name is from the login's destination and port, so one host is one socket; ssh's own %C
    /// would be forty characters.
    public static func socketPath(for plan: RemotePlan, in folder: URL) -> String? {
        let name = String(sha256Hex(Array("\(plan.destination):\(plan.port ?? 22)".utf8)).prefix(socketNameLength))
        let path = folder.path + "/" + name
        return path.utf8.count + sshTemporarySuffix <= socketPathLimit ? path : nil
    }

    /// Bocka's folder in the user's cache, for what this machine can make again: the shared logins'
    /// sockets and the copies of plans on other machines. BOCKA_CACHE_DIR moves it, as BOCKA_CONFIG_DIR
    /// moves the config, so a test or a script never touches the real one.
    public static func cacheFolder(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL {
        if let path = environment["BOCKA_CACHE_DIR"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("XyntetikBocka", isDirectory: true)
    }

    /// Where the shared logins' sockets are: the user's cache.
    public static func socketFolder(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        let folder = cacheFolder(environment: environment).appendingPathComponent("ssh", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { return nil }
        return folder
    }

    /// Losing the reader during a write is a connection error. Keep the
    /// signal policy of other threads and of future child processes intact.
    fileprivate static func writeRequest(_ line: Data, to input: FileHandle) throws {
        #if canImport(Darwin)
        guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.EIO)
        }
        #elseif canImport(Glibc)
        var mask = sigset_t(), previous = sigset_t(), pending = sigset_t()
        sigemptyset(&mask)
        sigaddset(&mask, SIGPIPE)
        guard pthread_sigmask(SIG_BLOCK, &mask, &previous) == 0 else { throw POSIXError(.EIO) }
        defer { pthread_sigmask(SIG_SETMASK, &previous, nil) }
        guard sigpending(&pending) == 0 else { throw POSIXError(.EIO) }
        let alreadyPending = sigismember(&pending, SIGPIPE) == 1
        #endif
        do {
            try input.write(contentsOf: line)
        } catch {
            #if canImport(Glibc)
            // Drain only a newly pending SIGPIPE before restoring the mask.
            // A process that ignores SIGPIPE produces no pending signal.
            if !alreadyPending {
                var zero = timespec()
                while sigtimedwait(&mask, nil, &zero) == -1 && errno == EINTR {}
            }
            #endif
            throw error
        }
    }

    /// The process that reaches the host: ssh, or the program `BOCKA_SSH` names, as GIT_SSH does for git.
    static func process(for plan: RemotePlan, environment: [String: String], shared: Bool) -> Process {
        let process = Process()
        let program = environment["BOCKA_SSH"].flatMap { $0.isEmpty ? nil : $0 } ?? "ssh"
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [program] + sshArguments(plan, sockets: shared ? socketFolder(environment: environment) : nil)
        return process
    }

    /// Sends one request and reads its answer. `BOCKA_SSH` names a program to run in place of ssh, as
    /// GIT_SSH does for git. Throws when the host cannot be reached or answers something else.
    public static func send(_ request: Request, to plan: RemotePlan, environment: [String: String] = ProcessInfo.processInfo.environment) throws -> Answer {
        let process = process(for: plan, environment: environment, shared: true), input = Pipe(), output = Pipe(), errors = Pipe()
        let program = environment["BOCKA_SSH"].flatMap { $0.isEmpty ? nil : $0 } ?? "ssh"
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { throw StoreError("cannot start \(program): \(error.localizedDescription)") }
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        // Still drain both outputs and reap the child on a broken pipe.
        let sent = (try? writeRequest(line, to: input.fileHandleForWriting)) != nil
        try? input.fileHandleForWriting.close()
        // Both pipes are read to their ends before the wait, so a long answer cannot fill one and stop the host.
        let said = Collected()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue(label: "bocka.remote.stderr").async {
            said.data = errors.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        process.waitUntilExit()
        let firstLine = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first.map { Data($0) } ?? Data()
        if sent, let answer = try? JSONDecoder().decode(Answer.self, from: firstLine) { return answer }
        let reason = String(decoding: said.data, as: UTF8.self).split(separator: "\n").last.map(String.init)
            ?? (process.terminationStatus == 0 ? "it answered nothing Bocka can read" : "ssh ended with \(process.terminationStatus)")
        throw StoreError("cannot reach the plan's host \(plan.host): \(reason)")
    }
}

/// What one pipe gave, read on another queue while the first is read here; the semaphore orders the two.
private final class Collected: @unchecked Sendable {
    var data = Data()
}

/// One login held open: requests go out a line each and each answer comes back as a line, for as long
/// as the caller keeps it. What fills a copy uses it, so a fill is one login however many files it
/// fetches. A connection that broke is started again by the next request.
public final class HostConnection: PlanHost {
    public let plan: RemotePlan
    /// How long one answer may take. A host that stops answering would otherwise hold its caller for
    /// good; past this the login is ended and the request fails as "cannot reach".
    public var timeout: TimeInterval = 20
    private let environment: [String: String]
    private var process: Process?
    /// Signalled by the login itself when it has ended.
    private var ended: DispatchSemaphore?
    /// How long a login is given to end once its input is closed, before it is ended for it.
    var closeLimit: TimeInterval = 5
    private var input: FileHandle?
    private var output: FileHandle?
    private var pending = Data()

    public init(plan: RemotePlan, environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.plan = plan
        self.environment = environment
    }

    deinit { close() }

    /// Ends the login from any thread, as a network that dropped would: whoever waits on it gets
    /// "cannot reach". For a window that has waited long enough.
    public func abandon() {
        if let process, process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    /// Closes the login and waits for it to end, from any thread.
    ///
    /// The login tells of its own end through its termination handler. `waitUntilExit` is not used:
    /// called from a thread other than the one that started the process, it can miss the end on macOS
    /// and never return, and this is called from a window's queue and from `deinit`, which are not
    /// that thread. A login that does not end when its input closes is ended for it: nothing of the
    /// plan is in its hands, so a window never hangs on one.
    public func close() {
        try? input?.close()
        if let process, let ended, ended.wait(timeout: .now() + closeLimit) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = ended.wait(timeout: .now() + closeLimit)
        }
        ended = nil
        process = nil
        input = nil
        output = nil
        pending = Data()
    }

    private func start() throws {
        // A login of its own, not the shared one of the commands: it stays for as long as its owner does.
        let process = RemoteCall.process(for: plan, environment: environment, shared: false)
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        do { try process.run() } catch { throw StoreError("cannot start ssh: \(error.localizedDescription)") }
        self.process = process
        self.ended = ended
        input = stdin.fileHandleForWriting
        output = stdout.fileHandleForReading
        pending = Data()
    }

    /// One request, one answer. Throws when the host cannot be reached, and the next call tries again.
    /// `limit` is this one answer's, when it is shorter than the connection's.
    public func send(_ request: RemoteCall.Request, limit: TimeInterval? = nil) throws -> RemoteCall.Answer {
        if process?.isRunning != true {
            close()
            try start()
        }
        guard let input, let output else { throw StoreError("cannot reach the plan's host \(plan.host)") }
        var line = try JSONEncoder().encode(request)
        line.append(0x0A)
        // The read below ends when the login does, so ending the login is what a time limit is.
        let waiting = process
        // Killed, not asked: a login that does not answer may not answer a request to stop either, and
        // nothing of the plan is in its hands.
        let watch = DispatchWorkItem { if let waiting, waiting.isRunning { kill(waiting.processIdentifier, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + min(timeout, limit ?? timeout), execute: watch)
        defer { watch.cancel() }
        do {
            try RemoteCall.writeRequest(line, to: input)
            while true {
                if let end = pending.firstIndex(of: 0x0A) {
                    let answer = pending[pending.startIndex..<end]
                    pending = Data(pending[pending.index(after: end)...])
                    guard let decoded = try? JSONDecoder().decode(RemoteCall.Answer.self, from: Data(answer)) else { break }
                    if let refused = decoded.refused { throw StoreError("refused by \(plan.host): \(refused)") }
                    return decoded
                }
                let more = output.availableData
                if more.isEmpty { break }
                pending.append(more)
            }
        } catch let error as StoreError {
            throw error
        } catch {
            // a pipe that broke: the host went away while the request was written
        }
        close()
        throw StoreError("cannot reach the plan's host \(plan.host)")
    }

    public func token() throws -> String { try token(limit: nil) }

    /// The token, with a limit of its own: the regular question of whether anything changed.
    public func token(limit: TimeInterval?) throws -> String {
        guard let token = try send(RemoteCall.Request(plan: plan.path, asking: "token"), limit: limit).token else { throw StoreError("\(plan.host) gave no token") }
        return token
    }

    public func manifest() throws -> PlanManifest {
        let answer = try send(RemoteCall.Request(plan: plan.path, asking: "manifest"))
        guard let token = answer.token, let files = answer.files else { throw StoreError("\(plan.host) gave no manifest") }
        return PlanManifest(token: token, files: files)
    }

    public func bytes(path: String, from: Int, count: Int) throws -> (data: Data, size: Int) {
        let answer = try send(RemoteCall.Request(plan: plan.path, asking: "read", path: path, from: from, count: count))
        guard let text = answer.data, let data = Data(base64Encoded: text), let size = answer.size else { throw StoreError("\(plan.host) gave no bytes of \(path)") }
        return (data, size)
    }
}

/// The plan's host as a window on a copy writes to it: each operation goes out as a request on the
/// one open connection, and when the host has done it the copy is brought up to the host before the
/// operation returns, so the window reads what the host has.
public final class RemoteWriter: PlanRequestSender, @unchecked Sendable {
    public let connection: HostConnection
    public let copy: PlanCopy
    private let now: () -> String

    public init(connection: HostConnection, copy: PlanCopy, now: @escaping () -> String = Mutator.utcTimestamp) {
        self.connection = connection
        self.copy = copy
        self.now = now
    }

    public func send(_ request: PlanRequest, based: [String: String]) throws -> ChangeSet {
        let answer = try connection.send(RemoteCall.Request(plan: connection.plan.path, applying: request, based: based, actor: Actor.app))
        // Refused or done, the copy is brought up to the host: a refusal is often that the host has moved on.
        try copy.fill(from: connection, address: connection.plan.text, now: now())
        if let denied = answer.denied { throw MutationError.refused(denied) }
        guard let change = answer.change else { throw StoreError("\(connection.plan.host) did not say what it changed") }
        return change
    }
}

/// A window's hold on a plan that another machine has: the copy it draws from, the one connection
/// its writes and its fills go over, and whether the host answered the last time it was asked.
/// Everything that talks to the host runs on one queue of its own, so a write from the window and
/// the regular question of whether anything changed never cross on the connection.
public final class RemoteSession: PlanRequestSender, @unchecked Sendable {
    public enum Outcome: Equatable, Sendable {
        /// The host has what the copy has.
        case same
        /// The copy was brought up to the host: read it again.
        case filled
        /// The host did not answer, with the reason. The copy stays as it was filled last.
        case away(String)
    }

    public let plan: RemotePlan
    public let copy: PlanCopy
    private let connection: HostConnection
    private let queue = DispatchQueue(label: "bocka.remote.session")
    private let now: () -> String
    /// What a window reads from its own thread, kept under a lock of its own and never behind the
    /// queue: a window that asked whether the host is away would otherwise wait for every question
    /// to the host that stands there.
    private let state = NSLock()
    private var awayReason: String?
    private var questionWaiting = false
    private var changesInFlight = 0
    /// When the host last answered that the copy is as it has it, and the state of the plan it
    /// answered for. Kept here at every answer; written to the copy at most once a minute and when
    /// the host goes away, so the copy's own note is never newer than the truth and a file is not
    /// rewritten every few seconds for a line that is rarely shown.
    private var lastAnswer: (time: String, token: String)?
    private var lastAnswerKept: String?
    private var reason: String? {
        get { state.lock(); defer { state.unlock() }; return awayReason }
        set { state.lock(); awayReason = newValue; state.unlock() }
    }

    public init(plan: RemotePlan, copy: PlanCopy? = nil, environment: [String: String] = ProcessInfo.processInfo.environment,
                timeout: TimeInterval = 20, now: @escaping () -> String = Mutator.utcTimestamp) {
        self.plan = plan
        self.copy = copy ?? PlanCopy(dir: PlanCopy.folder(for: plan))
        self.connection = HostConnection(plan: plan, environment: environment)
        self.connection.timeout = timeout
        self.now = now
    }

    /// A session is dropped by whoever held it last, and that is a window's own thread: when a plan
    /// is closed, when another is opened in its place. Nothing that can wait may run there, and closing
    /// a login waits for it to end, up to its limit when the host is silent. So the connection is
    /// handed to a thread of its own to be closed, and the one who dropped the session goes on at once.
    deinit {
        nonisolated(unsafe) let connection = self.connection
        Thread.detachNewThread { connection.close() }
    }

    /// Ends the login, as a network that dropped would. The next request starts another.
    func closeForTesting() { queue.sync { connection.close() } }

    /// Starts the login and asks it one thing, so that a test has a session with a login that is up.
    func startLoginForTesting() throws { try queue.sync { _ = try connection.token() } }

    /// Why the host is taken to be away, from the last time it was asked; nil when it answered.
    public var away: String? { reason }

    /// What the window says under the plan's name while the host is away.
    public var awayLine: String? { away.map { _ in lineWhenAway } }

    /// What the window says while it fetches the plan: the first time all of it, later what changed.
    public func lineWhileFetching(_ progress: PlanCopy.Progress?) -> String {
        guard let progress, progress.files > 0 else { return "Asking \(plan.host) for the plan." }
        return "Fetching the plan from \(plan.host): \(progress.words)."
    }

    /// What the window says while a change is on its way to the host, and once the host has been
    /// silent for a while, for how long and when the window gives up.
    /// `refused` once a click or a key came while the change was on its way: it was not taken, and
    /// the line says so for as long as the wait lasts.
    public func lineWhileSending(seconds: Int, refused: Bool = false) -> String {
        let line = seconds < 2 ? "Sending to \(plan.host)."
            : "Sending to \(plan.host): no answer for \(seconds) s. Given up on at \(Int(connection.timeout)) s."
        return refused ? line + " Nothing else is taken until then: what you just did was not." : line
    }

    /// What a window answers a change with while its writing is off.
    public var lineWhenWritingIsOff: String {
        "\(plan.host) cannot be reached: nothing can be changed until it answers."
    }

    /// Lets the thread that asked go on with its own work, drawing its window and counting the
    /// seconds, until the host has answered: it is called with a question that turns true then, and
    /// returns when it has. A window sets it. Without it a write waits where it was called.
    public var whileWaiting: ((_ answered: () -> Bool) -> Void)?

    /// Brings the copy up to the host off the caller's thread, for opening a plan without a blank
    /// wait. `progress` is heard at most ten times a second and once at the end; both are called on
    /// the session's own queue.
    public func bring(progress: @escaping @Sendable (PlanCopy.Progress) -> Void, done: @escaping @Sendable (Error?) -> Void) {
        queue.async { [self] in
            var told = Date.distantPast
            do {
                try reached {
                    _ = try copy.fill(from: connection, address: plan.text, now: now()) { state in
                        guard state.filesDone == state.files || Date().timeIntervalSince(told) >= 0.1 else { return }
                        told = Date()
                        progress(state)
                    }
                }
                done(nil)
            } catch {
                done(error)
            }
        }
    }

    /// The line after a change that got no answer: the host is away, and the change is not known to have failed.
    public var lineWhenAChangeGotNoAnswer: String {
        lineWhenAway + " The change just sent may or may not have been made there."
    }

    /// The same line, without asking whether the host is away: for a window that has just been told.
    /// The time is when the host last answered for the copy: its last word that nothing had changed,
    /// or the last fetch when there has been none since. It tells how old what the window shows is.
    public var lineWhenAway: String {
        "Copy from \(copyAsOf ?? "an earlier fill"): \(plan.host) cannot be reached. Nothing can be changed until it answers."
    }

    /// When the host last answered that the copy is as it has it, as this session holds it: nil before its first
    /// answer and after a fetch. Nothing is read.
    public var lastAnswered: String? {
        state.lock()
        defer { state.unlock() }
        return lastAnswer?.time
    }

    private var copyAsOf: String? {
        let held = copy.state
        state.lock()
        defer { state.unlock() }
        if let lastAnswer, lastAnswer.token == held?.token { return lastAnswer.time }
        return held?.asOf
    }

    /// The host said just now that the copy is as it has it.
    private func answered(_ token: String) {
        let time = now()
        state.lock()
        lastAnswer = (time, token)
        // the minute of an ISO time: its first sixteen characters
        let keep = lastAnswerKept?.prefix(16) != time.prefix(16)
        if keep { lastAnswerKept = time }
        state.unlock()
        if keep { copy.noteChecked(time, token: token) }
    }

    /// The host did not answer: its last answer goes to the copy as it stands, to the second.
    private func keepAnswer() {
        state.lock()
        let last = lastAnswer
        let keep = last != nil && lastAnswerKept != last?.time
        if keep { lastAnswerKept = last?.time }
        state.unlock()
        if keep, let last { copy.noteChecked(last.time, token: last.token) }
    }

    /// Something was fetched: the copy's own time is that fetch, and no older answer stands beside it.
    private func forgetAnswer() {
        state.lock()
        lastAnswer = nil
        lastAnswerKept = nil
        state.unlock()
    }

    private func reached<T>(_ work: () throws -> T) throws -> T {
        do {
            let value = try work()
            reason = nil
            return value
        } catch let error as MutationError {
            reason = nil   // the host answered: it said no
            throw error
        } catch {
            reason = "\(error)"
            throw error
        }
    }

    /// Brings the copy up to the host now, on the caller's thread: for opening the plan.
    public func fill() throws {
        try queue.sync { try reached { _ = try copy.fill(from: connection, address: plan.text, now: now()) } }
    }

    /// One operation of the window's, done by the host; the copy is filled before this returns,
    /// after a refusal as after a write.
    public func send(_ request: PlanRequest, based: [String: String]) throws -> ChangeSet {
        let work: () throws -> ChangeSet = { [self] in
            try reached {
                let answer = try connection.send(RemoteCall.Request(plan: plan.path, applying: request, based: based, actor: Actor.app))
                _ = try copy.fill(from: connection, address: plan.text, now: now())
                if let denied = answer.denied { throw MutationError.refused(denied) }
                guard let change = answer.change else { throw StoreError("\(plan.host) did not say what it changed") }
                return change
            }
        }
        state.lock()
        changesInFlight += 1
        state.unlock()
        defer {
            state.lock()
            changesInFlight -= 1
            state.unlock()
        }
        guard let whileWaiting else { return try queue.sync(execute: unsure(work)) }
        // The host is asked on the session's queue, and the caller keeps its own thread until the answer is in.
        // The limit counts from here, where the window asked: a question to the host that stands before
        // this one on the queue and gets no answer would otherwise add its own wait to it.
        let answer = Answered()
        let asked = Date()
        queue.async { answer.set(Result(catching: self.unsure(work))) }
        whileWaiting { [connection] in
            if !answer.isIn, Date().timeIntervalSince(asked) >= connection.timeout { connection.abandon() }
            return answer.isIn
        }
        return try answer.get()
    }

    /// A change whose answer never came may have been made all the same: the request can have reached
    /// the host and only the answer been lost. The window must not say it was not made.
    private func unsure(_ work: @escaping () throws -> ChangeSet) -> () throws -> ChangeSet {
        { [plan] in
            do {
                return try work()
            } catch let error as MutationError {
                throw error
            } catch {
                throw StoreError("\(plan.host) did not answer. The change may or may not have been made there: the window shows the plan as the host has it when it answers again.")
            }
        }
    }

    /// How long the regular question to the host may take.
    static let questionLimit: TimeInterval = 5

    /// Asks the host whether anything changed, off the caller's thread, and fills the copy when it did.
    /// `done` is called on the session's own queue: a window takes it to its main thread itself.
    ///
    /// One question at a time, and none while a change is on its way: the timer that asks goes on
    /// ticking while the host is silent, and its questions would otherwise stand in a row on the
    /// queue, each with its own wait, before and after the change.
    public func poll(_ done: @escaping @Sendable (Outcome) -> Void) {
        state.lock()
        let skip = questionWaiting || changesInFlight > 0
        if !skip { questionWaiting = true }
        state.unlock()
        guard !skip else { return }
        queue.async { [self] in
            defer {
                state.lock()
                questionWaiting = false
                state.unlock()
            }
            let wasAway = reason != nil
            do {
                // Asked with a short limit of its own: it is a question of a few milliseconds. The
                // connection's limit, which a change is held to and the window's line names, stays as it is.
                let token = try reached { try connection.token(limit: RemoteSession.questionLimit) }
                if token == copy.state?.token {
                    answered(token)
                    done(wasAway ? .filled : .same)   // back, with nothing new: the window still has to take its line down
                } else {
                    try reached { _ = try copy.fill(from: connection, address: plan.text, now: now()) }
                    forgetAnswer()
                    done(.filled)
                }
            } catch {
                keepAnswer()
                done(.away("\(error)"))
            }
        }
    }
}

/// The answer to one request, set on the session's queue and read on the thread that waits for it.
private final class Answered: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<ChangeSet, Error>?

    var isIn: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    func set(_ value: Result<ChangeSet, Error>) {
        lock.lock()
        result = value
        lock.unlock()
    }

    func get() throws -> ChangeSet {
        lock.lock()
        defer { lock.unlock() }
        guard let result else { throw StoreError("no answer from the host yet") }
        return try result.get()
    }
}
