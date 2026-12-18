#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// A launch binds once. Each window keeps its connection open so the supervisor can distinguish
/// servers started by the app from those a user started in a terminal.
@MainActor
public final class RunnerRoles {
    public struct Target: Equatable, Sendable {
        public let url: String
        public let model: String
        public let role: String
        public let instance: String?
    }
    public enum Choice: Equatable, Sendable {
        case legacy
        case selected(Target)
        case blocked(String)
    }

    private let program: URL?
    private let record: URL?
    private var connection: RunnerConnection?
    private var generation = 0
    private var lastBusy: [String: [String]] = [:]

    public init(program: URL? = RunnerControl.ownProgram(), home: String? = ProcessInfo.processInfo.environment["HOME"]) {
        self.program = program
        record = home.map { URL(fileURLWithPath: $0).appendingPathComponent(".dojo/runner-control/roles.json") }
    }

    public func resolve(_ kind: HarnessKind, stillOpen: () -> Bool, loading: (String) -> Void) async -> Choice {
        guard kind == .pi || kind == .deshi else { return .legacy }
        guard let record else { return .legacy }
        var info = stat()
        if lstat(record.path, &info) != 0 {
            return errno == ENOENT && connection == nil ? .legacy : .blocked("Cannot read the Runner roles.")
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(), info.st_nlink == 1,
              let program, case .success(let helper) = RunnerControl.helper(beside: program) else {
            return .blocked("Check the local Runner roles file and the controller beside Dojo.")
        }
        let epoch = generation
        func active() -> Bool { epoch == generation && stillOpen() && !Task.isCancelled }
        loading("Connecting to Runner")
        var wire: RunnerConnection?
        do {
            if connection == nil {
                let reply = await RunnerControl.invoke(helper: helper, words: ["ensure", "--json"], timeout: 12)
                guard active() else { return .blocked("Launch cancelled.") }
                if connection == nil {
                    guard case .response(let data, 0) = reply,
                          let path = try JSONDecoder().decode(Reply.self, from: data).checked().socket else {
                        return .blocked("The local Runner supervisor did not answer.")
                    }
                    lastBusy = [:]
                    connection = RunnerConnection(path: path)
                }
            }
            guard let channel = connection else { throw Failure.invalid }
            wire = channel
            var wait: String?
            let clock = ContinuousClock()
            let end = clock.now.advanced(by: .seconds(600))
            while active(), clock.now < end {
                if let id = wait {
                    let op = try await channel.ask("operation.get", ["operation_id": id])
                    if let message = op.error?.message { throw Failure.refused(message) }
                    switch op.phase {
                    case "done": wait = nil
                    case "failed", "cancelled": throw Failure.refused("Runner did not finish starting.")
                    case .some:
                        try await Task.sleep(nanoseconds: 300_000_000)
                        continue
                    case nil: throw Failure.invalid
                    }
                    guard active() else { break }
                }
                let result = try await channel.ask("role.resolve", ["harness": kind.rawValue])
                guard active() else { break }
                if let id = result.wait, !id.isEmpty {
                    loading("Starting Runner for " + RunnerControl.shown(result.effective_role ?? kind.rawValue))
                    wait = id
                    continue
                }
                guard let role = result.effective_role, ["primary", "helper"].contains(role),
                      let url = result.url.flatMap(Self.localAPI),
                      let model = result.target?.model, !model.isEmpty, !model.utf8.contains(0) else { throw Failure.invalid }
                return .selected(Target(url: url, model: model, role: role, instance: result.instance_id))
            }
            return .blocked(active() ? "Runner took too long to start." : "Launch cancelled.")
        } catch Failure.refused(let message) {
            return .blocked(RunnerControl.shown(message))
        } catch {
            if wire === connection { connection = nil }
            return .blocked("Cannot reach the configured Runner role. Check the Runner tab.")
        }
    }

    /// Only changes to the set of running panes matter. A quiet HTTP interval
    /// between tool calls does not mean that a pane has finished its turn.
    public func activity(_ snapshot: @autoclosure () -> [String: [String]]) {
        guard let channel = connection else { return }
        let busy = snapshot()
        guard busy != lastBusy else { return }
        lastBusy = busy
        channel.activity(busy)
    }

    public func quit() {
        lastBusy = [:]
        generation += 1
        connection?.quit()
        connection = nil
    }

    nonisolated static func localAPI(_ text: String) -> String? {
        guard let u = URLComponents(string: text), u.scheme == "http", u.user == nil, u.password == nil,
              u.query == nil, u.fragment == nil, u.path.isEmpty || u.path == "/",
              let port = u.port, (1...65535).contains(port), let host = u.host?.lowercased() else { return nil }
        if host == "localhost" || host == "[::1]" || host == "::1" {
            return "http://\(host == "localhost" ? host : "[::1]"):\(port)/v1"
        }
        var ip = in_addr()
        guard host.hasPrefix("127."), inet_pton(AF_INET, host, &ip) == 1 else { return nil }
        return "http://\(host):\(port)/v1"
    }
}

private enum Failure: Error {
    case invalid
    case refused(String)
}

private struct Reply: Decodable {
    struct Problem: Decodable { let message: String }
    struct Result: Decodable, Sendable {
        struct Target: Decodable { let model: String? }
        let socket, url, effective_role, wait, phase, instance_id: String?
        let target: Target?
        let error: Problem?
    }
    let schema, id: String?
    let ok: Bool
    let result: Result?
    let error: Problem?

    func checked() throws -> Result {
        guard schema == RunnerControl.schema else { throw Failure.invalid }
        if !ok, let message = error?.message { throw Failure.refused(message) }
        guard ok, let result else { throw Failure.invalid }
        return result
    }
}

/// Serialize short RPCs on one socket. A model load is polled between RPCs, so another pane
/// can join a pending start. This connection never subscribes to unsolicited events.
private final class RunnerConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dojo.runner.roles")
    private let path: String
    private var fd: Int32 = -1
    private var ended = false

    init(path: String) { self.path = path }
    deinit { if fd >= 0 { close(fd) } }

    func ask(_ name: String, _ params: [String: String]) async throws -> Reply.Result {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    guard !self.ended else { throw Failure.invalid }
                    if self.fd < 0 {
                        try self.open()
                        _ = try self.call("desktop.hello", [:])
                    }
                    continuation.resume(returning: try self.call(name, params))
                } catch Failure.refused(let why) {
                    continuation.resume(throwing: Failure.refused(why))
                } catch {
                    self.end()
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func activity(_ busy: [String: [String]]) {
        queue.async {
            guard self.fd >= 0 else { return }
            do {
                _ = try self.call("pane.use", ["busy": busy])
            } catch {
                // A stale hold is worse than a disconnect. The supervisor
                // removes all holds for this socket on EOF.
                self.end()
            }
        }
    }

    private func end() {
        ended = true
        if fd >= 0 { close(fd); fd = -1 }
    }

    func quit() {
        // Queue the quit before the application exits. If a call is stuck, the
        // supervisor sees a lost desktop and uses its normal drain policy.
        let sent = DispatchSemaphore(value: 0)
        queue.async {
            defer { self.end(); sent.signal() }
            if self.fd >= 0 { _ = try? self.write("desktop.quit", [:]) }
        }
        _ = sent.wait(timeout: .now() + .milliseconds(150))
    }

    private func open() throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard path.hasPrefix("/"), !path.utf8.contains(0), bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw Failure.invalid
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        #if canImport(Darwin)
        address.sun_len = UInt8(length)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var one: Int32 = 1
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else { throw Failure.invalid }
        #else
        fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        #endif
        guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw Failure.invalid }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        guard result == 0 else { throw Failure.invalid }
    }

    private func write(_ name: String, _ params: [String: Any]) throws -> String {
        let id = UUID().uuidString
        var line = try JSONSerialization.data(withJSONObject: [
            "schema": RunnerControl.schema, "id": id, "op": name, "params": params
        ])
        line.append(10)
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        guard line.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, flags) }) == line.count else { throw Failure.invalid }
        return id
    }

    private func call(_ name: String, _ params: [String: Any]) throws -> Reply.Result {
        let id = try write(name, params)
        var line = Data()
        var bytes = [UInt8](repeating: 0, count: 8192)
        let until = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while line.count < RunnerControl.answerMax {
            let now = DispatchTime.now().uptimeNanoseconds
            var polling = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard now < until, poll(&polling, 1, Int32((until - now) / 1_000_000)) > 0 else { throw Failure.invalid }
            let count = recv(fd, &bytes, bytes.count, 0)
            guard count > 0, line.count + count <= RunnerControl.answerMax else { throw Failure.invalid }
            line.append(contentsOf: bytes.prefix(count))
            if line.last == 10 {
                let reply = try JSONDecoder().decode(Reply.self, from: line)
                guard reply.id == id else { throw Failure.invalid }
                return try reply.checked()
            }
        }
        throw Failure.invalid
    }
}
