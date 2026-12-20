import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Private to the local window. The card ID is new for every connection, even if a
/// previous request ID is repeated. Nothing in a hook supplies preview text.
public struct DeshiApproval: Identifiable, Sendable {
    public enum Choice: String, Sendable { case once = "allow_once", deny }
    public let id = UUID()
    public let preview: String
    public var heading: String {
        let count = preview.utf8.filter { $0 == 10 }.count + 1
        return "Allow this shell command? · " + (count == 1 ? "1 line" : "\(count) lines")
    }

    private static func reviewable(_ text: String) -> Bool {
        let lines = text.components(separatedBy: "\n")
        return lines.count <= 4 && lines.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            && !text.unicodeScalars.contains {
                $0.properties.generalCategory == .format || [0x034F, 0x115F, 0x1160, 0x3164, 0xFFA0, 0x2065].contains($0.value)
            }
    }
    let request, run: UUID

    static func decode(_ line: Data, tokens: [String]) -> Self? {
        guard line.count <= 65536, line.last == 10, !line.dropLast().contains(10),
              let fields = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              fields.count == 7, DeshiActivity.positiveInteger(fields["v"]) == 1,
              fields["type"] as? String == "offer", fields["tool"] as? String == "bash",
              fields["choices"] as? [String] == ["allow_once", "deny"],
              let request = DeshiActivity.uuid(fields["approval_id"]), let run = DeshiActivity.uuid(fields["run_id"]),
              let body = fields["preview"] as? [String: String], body.count == 2, body["kind"] == "command",
              let text = body["text"], (1...4096).contains(text.utf8.count),
              reviewable(text),
              text.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)
                .subtracting(CharacterSet(charactersIn: "\n\t"))) == nil,
              Redact.apply(text, tokens: tokens).count == 0 else { return nil }
        return Self(preview: text, request: request, run: run)
    }

    func reply(_ choice: Choice) -> Data {
        Data("{\"v\":1,\"type\":\"decision\",\"approval_id\":\"\(request.uuidString.lowercased())\",\"decision\":\"\(choice.rawValue)\"}\n".utf8)
    }
}

/// One local launch, one peer process and at most one live request. All descriptors
/// are nonblocking. Dispatch tells the owner about new bytes and disconnects.
@MainActor final class ApprovalSocket {
    #if os(Linux)
    static let stream = Int32(SOCK_STREAM.rawValue)
    #else
    static let stream = SOCK_STREAM
    #endif

    let path: String
    private let folder: String
    private let pid: () -> pid_t
    private let receive: (Data?) -> DeshiApproval?
    private var listener: DispatchSourceRead?
    private var client: DispatchSourceRead?
    private var line = Data()
    private(set) var card: DeshiApproval?
    private var generation = 0

    init?(pid: @escaping () -> pid_t, receive: @escaping (Data?) -> DeshiApproval?) {
        self.pid = pid
        self.receive = receive
        // A short absolute path fits sun_path on both systems. mkdtemp sets 0700.
        var template = Array("/tmp/dojo-decide-XXXXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { return nil }
        folder = String(cString: template)
        path = folder + "/d.sock"
        let fd = socket(AF_UNIX, Self.stream, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        #if !os(Linux)
        address.sun_len = UInt8(size)
        #endif
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        guard fd >= 0, Self.prepare(fd),
              withUnsafePointer(to: &address, { ptr in
                  ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
              }) == 0, listen(fd, 4) == 0 else {
            if fd >= 0 { close(fd) }
            unlink(path)
            rmdir(folder)
            return nil
        }
        listener = Self.watch(fd) { [weak self] in self?.acceptOne(fd) }
    }

    private static func prepare(_ fd: Int32) -> Bool {
        #if !os(Linux)
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4) == 0 else { return false }
        #endif
        return fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    private static func watch(_ fd: Int32, _ ready: @escaping @MainActor () -> Void) -> DispatchSourceRead {
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { ready() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func matches(_ fd: Int32) -> Bool {
        let expected = pid()
        guard expected > 1 else { return false }
        #if os(Linux)
        // Linux struct ucred is pid, uid and gid, each four bytes.
        var creds = [UInt32](repeating: 0, count: 3)
        var length: socklen_t = 12
        return getsockopt(fd, SOL_SOCKET, SO_PEERCRED, &creds, &length) == 0 &&
            length == 12 && creds[0] == UInt32(expected) && creds[1] == geteuid()
        #else
        var uid: uid_t = 0, gid: gid_t = 0, peer: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid() &&
            getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &length) == 0 &&
            length == MemoryLayout<pid_t>.size && peer == expected
        #endif
    }

    private func acceptOne(_ fd: Int32) {
        guard listener != nil else { return }
        let next = accept(fd, nil, nil)
        guard next >= 0 else { return }
        guard Self.prepare(next), matches(next) else { close(next); return }
        withdraw()
        generation &+= 1
        let now = generation
        client = Self.watch(next) { [weak self] in
            guard let self, self.generation == now, self.client != nil else { return }
            self.readLine(next)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.generation == now, self.card == nil else { return }
            self.withdraw()
        }
    }

    private func readLine(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 8192)
        let n = recv(fd, &bytes, bytes.count, 0)
        if n < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard n > 0, card == nil, line.count + n <= 65536 else { withdraw(); return }
        line.append(contentsOf: bytes.prefix(n))
        guard line.contains(10) else { return }
        card = receive(line)
        line.removeAll()
        if card == nil { withdraw() }
    }

    /// Check for an already answered prompt before writing, even if the click
    /// was queued ahead of the disconnect notification.
    func answer(_ id: UUID, _ choice: DeshiApproval.Choice) -> Bool {
        guard let card, card.id == id, let client else { return false }
        defer { withdraw() }
        let fd = Int32(client.handle)
        var byte: UInt8 = 0
        guard matches(fd), recv(fd, &byte, 1, Int32(MSG_PEEK)) == -1, errno == EAGAIN else { return false }
        #if os(Linux)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        let data = card.reply(choice)
        return data.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, flags) == $0.count }
    }

    func withdraw() {
        client?.cancel()
        client = nil
        line.removeAll()
        if card != nil {
            card = nil
            _ = receive(nil)
        }
    }

    func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        unlink(path)
        rmdir(folder)
        withdraw()
    }

    deinit {
        client?.cancel()
        if let listener {
            listener.cancel()
            unlink(path)
            rmdir(folder)
        }
    }
}
