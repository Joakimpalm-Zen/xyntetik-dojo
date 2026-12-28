import Foundation
#if canImport(Network)
import Network
#else
import Glibc
#endif

/// A parsed HTTP/1.1 request. Only what the bus needs.
public struct HTTPRequest: Equatable, Sendable {
    public let method: String
    public let path: String
    /// Header names in lowercase.
    public let headers: [String: String]
    public let body: Data

    public enum Parse: Equatable, Sendable {
        case incomplete
        case invalid
        case complete(HTTPRequest)
    }

    public static let maxHeaderBytes = 16 * 1024
    public static let maxBodyBytes = 1024 * 1024

    public static func parse(_ data: Data) -> Parse {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > maxHeaderBytes ? .invalid : .incomplete
        }
        guard data.distance(from: data.startIndex, to: end.upperBound) <= maxHeaderBytes else { return .invalid }
        guard let head = String(data: data[data.startIndex..<end.lowerBound], encoding: .utf8) else { return .invalid }
        var lines = head.components(separatedBy: "\r\n")
        let start = lines.removeFirst().split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1.") else { return .invalid }
        var headers: [String: String] = [:]
        var bodyLength: Int?
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if name == "content-length" {
                guard let n = Int(value), n >= 0, n <= maxBodyBytes,
                      bodyLength == nil || bodyLength == n else { return .invalid }
                bodyLength = n
            }
            headers[name] = value
        }
        let length = bodyLength ?? 0
        let bodyStart = end.upperBound
        guard data.distance(from: bodyStart, to: data.endIndex) >= length else { return .incomplete }
        let body = data[bodyStart..<data.index(bodyStart, offsetBy: length)]
        return .complete(HTTPRequest(method: String(start[0]), path: String(start[1]), headers: headers, body: Data(body)))
    }

    public static func response(status: Int, body: Data) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 401: reason = "Unauthorized"
        case 404: reason = "Not Found"
        case 409: reason = "Conflict"
        case 413: reason = "Payload Too Large"
        default: reason = "Error"
        }
        var head = "HTTP/1.1 \(status) \(reason)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        if !body.isEmpty { head += "Content-Type: application/json\r\n" }
        return Data((head + "\r\n").utf8) + body
    }
}

#if canImport(Network)
/// The bus's HTTP server on the loopback interface. One request per connection.
@MainActor
public final class BusServer {
    public typealias Handler = @MainActor (_ path: String, _ token: String?, _ body: Data) -> (status: Int, body: Data)

    /// How long a connection has to send its whole request before it is closed.
    public var requestDeadline: TimeInterval = 10
    private let listener: NWListener
    private let handler: Handler
    /// The connections that are open, so that stopping ends them too.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    /// Those of them whose whole request has not come yet.
    private var waiting: Set<ObjectIdentifier> = []
    /// Set by `stop`. A callback that was already on the main queue then still runs, after the cancel: it
    /// finds this and does nothing but cancel its connection.
    private var stopped = false
    /// Takes a request it will answer later, by returning true; anything else goes to the handler.
    public var deferred: (@MainActor (_ path: String, _ token: String?, _ body: Data,
                                      _ reply: @escaping @MainActor (Int, Data) -> Void) -> Bool)?

    /// - Parameter port: 0 picks a free port (tests); read `port` after `start`.
    public init(port: UInt16, handler: @escaping Handler) throws {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.allowLocalEndpointReuse = true
        let nwPort = port == 0 ? NWEndpoint.Port.any : NWEndpoint.Port(rawValue: port)!
        listener = try NWListener(using: params, on: nwPort)
        self.handler = handler
    }

    public var port: UInt16? { listener.port?.rawValue }

    /// Starts listening; `ready` gets nil once the port is bound, or the error.
    public func start(ready: @escaping @MainActor (Error?) -> Void) {
        var reported = false
        listener.stateUpdateHandler = { state in
            MainActor.assumeIsolated {
                switch state {
                case .ready:
                    if !reported { reported = true; ready(nil) }
                case .failed(let error):
                    if !reported { reported = true; ready(error) }
                default:
                    break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            MainActor.assumeIsolated { self?.accept(connection) }
        }
        listener.start(queue: .main)
    }

    public func stop() {
        listener.cancel()
        // Also the ones whose answer is still to come (a relayed program that has not ended): closed here,
        // or the client would wait out its own timeout on a server that is gone.
        stopped = true
        let open = Array(connections.values)
        connections = [:]
        waiting = []
        for connection in open { connection.cancel() }
    }

    private func accept(_ connection: NWConnection) {
        guard !stopped else { return connection.cancel() }
        // Loopback only, also when the interface restriction is not honoured.
        if case .hostPort(let host, _) = connection.endpoint {
            let h = "\(host)"
            guard h == "127.0.0.1" || h == "::1" || h.hasPrefix("127.") || h == "::ffff:127.0.0.1" else {
                connection.cancel()
                return
            }
        }
        let id = ObjectIdentifier(connection)
        connections[id] = connection
        // Out of the list only once it is cancelled. One that failed is cancelled here: left in the list
        // uncancelled it would be dropped from it and `stop` could no longer end it.
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            MainActor.assumeIsolated {
                switch state {
                case .cancelled:
                    self?.connections[id] = nil
                    self?.waiting.remove(id)
                case .failed: connection?.cancel()
                default: break
                }
            }
        }
        // A client that never sends its whole request gives the connection back after the deadline.
        waiting.insert(id)
        // Out of the waiting set here and now, not when the cancel is reported: a receive already on the
        // main queue behind this timer finds it gone and runs no request on a connection that was given up.
        DispatchQueue.main.asyncAfter(deadline: .now() + requestDeadline) { [weak self, weak connection] in
            MainActor.assumeIsolated {
                guard let self, self.waiting.remove(id) != nil else { return }
                connection?.cancel()
            }
        }
        connection.start(queue: .main)
        receive(connection, Data())
    }

    private func receive(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                // Every receive comes while the whole request is still awaited; one that comes after the
                // deadline gave the connection up, or after a stop, is dropped.
                guard let self, !self.stopped, self.waiting.contains(ObjectIdentifier(connection)) else { return connection.cancel() }
                var buffer = buffer
                if let data { buffer.append(data) }
                switch HTTPRequest.parse(buffer) {
                case .complete(let request):
                    self.waiting.remove(ObjectIdentifier(connection))
                    // D15 (b): the outside route has a token of its own, in a header of its own.
                    let token = request.path.hasPrefix("/outside") ? request.headers["x-dojo-outside-token"]
                                                                   : request.headers["x-dojo-token"]
                    if self.deferred?(request.path, token, request.body, { [weak self] status, body in
                        guard let self else { return connection.cancel() }
                        self.reply(connection, status, body)
                    }) == true { return }
                    let result = self.handler(request.path, token, request.body)
                    self.reply(connection, result.status, result.body)
                case .invalid:
                    self.waiting.remove(ObjectIdentifier(connection))
                    self.reply(connection, 400, Data(#"{"error":"bad request"}"#.utf8))
                case .incomplete:
                    if isComplete || error != nil {
                        connection.cancel()
                    } else {
                        self.receive(connection, buffer)
                    }
                }
            }
        }
    }

    private func reply(_ connection: NWConnection, _ status: Int, _ body: Data) {
        // After a stop, or for a connection that has ended meanwhile, there is no one to answer.
        guard !stopped, connections[ObjectIdentifier(connection)] != nil else { return connection.cancel() }
        connection.send(content: HTTPRequest.response(status: status, body: body), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}
#else
/// The bus's HTTP server on the loopback interface. One request per connection.
///
/// Linux has no Network framework: a socket bound to 127.0.0.1, read on the main queue as the Mac's
/// connections are. A reply is written on a queue of its own, so a client that reads slowly holds no pane.
@MainActor
public final class BusServer {
    public typealias Handler = @MainActor (_ path: String, _ token: String?, _ body: Data) -> (status: Int, body: Data)

    private final class Connection {
        let fd: Int32
        var source: DispatchSourceRead?
        var buffer = Data()
        /// Its request is in and nothing more is read: the source is suspended until the answer is written.
        var answering = false
        /// The answer is being written on another queue, which closes the connection when it is done.
        var writing = false
        init(fd: Int32) { self.fd = fd }
    }

    /// How long a connection has to send its whole request before it is closed.
    public var requestDeadline: TimeInterval = 10
    private let requested: UInt16
    private let handler: Handler
    private var fd: Int32 = -1
    private var source: DispatchSourceRead?
    private var acceptPaused = false
    private let acceptBackoff: TimeInterval = 0.1
    private var connections: [Int32: Connection] = [:]
    public private(set) var port: UInt16?
    /// Takes a request it will answer later, by returning true; anything else goes to the handler.
    public var deferred: (@MainActor (_ path: String, _ token: String?, _ body: Data,
                                      _ reply: @escaping @MainActor (Int, Data) -> Void) -> Bool)?

    /// - Parameter port: 0 picks a free port (tests); read `port` after `start`.
    public init(port: UInt16, handler: @escaping Handler) throws {
        requested = port
        self.handler = handler
    }

    /// Starts listening; `ready` gets nil once the port is bound, or the error.
    public func start(ready: @escaping @MainActor (Error?) -> Void) {
        let failure = listen()
        DispatchQueue.main.async { MainActor.assumeIsolated { ready(failure) } }
    }

    public func stop() {
        if acceptPaused {
            acceptPaused = false
            source?.resume()
        }
        source?.cancel()
        source = nil
        // Also the ones whose answer is still to come (a relayed program that has not ended): closed here,
        // or the client would wait out its own timeout on a server that is gone.
        // One whose answer is being written is ended by its writer, which still holds the descriptor: the
        // socket is shut down so that the write ends now.
        for connection in Array(connections.values) {
            if connection.writing { shutdown(connection.fd, Int32(SHUT_RDWR)) } else { drop(connection) }
        }
    }

    /// Binds 127.0.0.1 and listens. Nil, or the error.
    private func listen() -> Error? {
        func failed() -> Error {
            let error = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            if fd >= 0 { close(fd); fd = -1 }
            return error
        }
        fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue) | Int32(SOCK_NONBLOCK.rawValue) | Int32(SOCK_CLOEXEC.rawValue), 0)
        guard fd >= 0 else { return failed() }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requested.bigEndian
        address.sin_addr = in_addr(s_addr: UInt32(0x7f00_0001).bigEndian)
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
        }
        guard bound == 0, Glibc.listen(fd, 64) == 0 else { return failed() }
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard named == 0 else { return failed() }
        port = UInt16(bigEndian: address.sin_port)
        let listening = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: listening, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.accept() } }
        source.setCancelHandler { close(listening) }
        source.resume()
        self.source = source
        return nil
    }

    private func accept() {
        guard source != nil, !acceptPaused else { return }
        for _ in 0..<32 {
            guard connections.count < 64 else { pauseAccept(); return }
            let client = Glibc.accept(fd, nil, nil)
            if client < 0 {
                let err = errno
                if err == EINTR || err == ECONNABORTED || err == EPROTO { continue }
                if err != EAGAIN && err != EWOULDBLOCK { pauseAccept() }
                return
            }
            _ = fcntl(client, F_SETFL, fcntl(client, F_GETFL) | O_NONBLOCK)
            _ = fcntl(client, F_SETFD, FD_CLOEXEC)
            let connection = Connection(fd: client)
            let source = DispatchSource.makeReadSource(fileDescriptor: client, queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.receive(connection) } }
            source.setCancelHandler { close(client) }
            connection.source = source
            connections[client] = connection
            source.resume()
            // A client that never sends its whole request gives the descriptor back after the deadline.
            // Held weakly: a connection that was answered and closed is not kept until the timer.
            DispatchQueue.main.asyncAfter(deadline: .now() + requestDeadline) { [weak self, weak connection] in
                MainActor.assumeIsolated {
                    guard let self, let connection, self.connections[client] === connection, !connection.answering else { return }
                    self.drop(connection)
                }
            }
        }
    }

    /// Suspends the listening source briefly after an error like EMFILE so a readable listening socket does
    /// not spin on the main queue while descriptors are exhausted.
    private func pauseAccept() {
        guard !acceptPaused, let source else { return }
        acceptPaused = true
        source.suspend()
        DispatchQueue.main.asyncAfter(deadline: .now() + acceptBackoff) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.acceptPaused, let source = self.source else { return }
                self.acceptPaused = false
                source.resume()
            }
        }
    }

    private func receive(_ connection: Connection) {
        var chunk = [UInt8](repeating: 0, count: 65536)
        var ended = false
        let limit = HTTPRequest.maxHeaderBytes + HTTPRequest.maxBodyBytes
        for _ in 0..<4 {
            let remaining = limit - connection.buffer.count
            if remaining <= 0 { break }
            let n = read(connection.fd, &chunk, min(chunk.count, remaining))
            if n > 0 { connection.buffer.append(contentsOf: chunk[0..<n]); continue }
            if n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) { ended = true }
            if n < 0 && errno == EINTR { continue }
            break
        }
        switch HTTPRequest.parse(connection.buffer) {
        case .complete(let request):
            // one request per connection: nothing more is read from it
            connection.source?.suspend()
            connection.answering = true
            connection.buffer = Data()   // the request is parsed: its bytes, up to a megabyte, are not kept
            // D15 (b): the outside route has a token of its own, in a header of its own.
            let token = request.path.hasPrefix("/outside") ? request.headers["x-dojo-outside-token"]
                                                           : request.headers["x-dojo-token"]
            if deferred?(request.path, token, request.body, { [weak self] status, body in
                self?.reply(connection, status, body)
            }) == true { return }
            let result = handler(request.path, token, request.body)
            reply(connection, result.status, result.body)
        case .invalid:
            connection.source?.suspend()
            connection.answering = true
            reply(connection, 400, Data(#"{"error":"bad request"}"#.utf8))
        case .incomplete:
            if connection.buffer.count >= limit {
                connection.source?.suspend()
                connection.answering = true
                reply(connection, 413, Data())
            } else if ended { drop(connection) }
        }
    }

    /// Writes the answer off the main queue, then closes. The connection's source is suspended here.
    private func reply(_ connection: Connection, _ status: Int, _ body: Data) {
        // One answer for a connection: a second would be a second writer on the same descriptor.
        guard connections[connection.fd] === connection, !connection.writing else { return }
        let fd = connection.fd
        connection.writing = true
        let bytes = [UInt8](HTTPRequest.response(status: status, body: body))
        // A thread of the answer's own, and not a block on the shared queue: such a block runs when one
        // of that queue's threads is free, and with all of them taken no pane got an answer from the bus.
        Thread.detachNewThread {
            var sent = 0
            var readable = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let deadline = DispatchTime.now() + .seconds(5)
            while sent < bytes.count, DispatchTime.now() < deadline {
                let n = bytes[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
                if n > 0 { sent += n; continue }
                guard n < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR else { break }
                // a client that takes nothing for five seconds is given up
                let now = DispatchTime.now()
                guard now < deadline else { break }
                let ms = (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000
                if poll(&readable, 1, Int32(ms)) <= 0 { break }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.drop(connection) } }
        }
    }

    /// Closes a connection. A suspended source is resumed first: a source is cancelled only while it runs.
    private func drop(_ connection: Connection) {
        guard connections[connection.fd] === connection else { return }
        connections[connection.fd] = nil
        if connection.answering { connection.source?.resume() }
        connection.answering = false
        connection.source?.cancel()
        connection.source = nil
    }
}
#endif
