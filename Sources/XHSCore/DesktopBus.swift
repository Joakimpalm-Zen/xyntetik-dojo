import Foundation

/// Files under the state folder chosen for this window.
public struct StatePaths: Sendable {
    public let root: URL

    public init(root: URL) { self.root = root }

    public var hostsFile: URL { root.appendingPathComponent("hosts") }
    public var foldersFile: URL { root.appendingPathComponent("folders") }
    public var panesFile: URL { root.appendingPathComponent("panes.json") }
    public var unrestrictedFile: URL { root.appendingPathComponent("unrestricted") }
    public var notificationsFile: URL { root.appendingPathComponent("notifications") }
    public var relayFile: URL { root.appendingPathComponent("relay") }
    public var auditFolder: URL { root.appendingPathComponent("audit") }
    public var liveFile: URL { root.appendingPathComponent("live.json") }
    public var outsideSwitch: URL { root.appendingPathComponent("outside") }
    public var outsideTokenFile: URL { root.appendingPathComponent("outside-token") }
    public var windowFile: URL { root.appendingPathComponent("window") }
}

/// Start the loopback server and connect it to the window's bus on either desktop.
@MainActor
public final class DesktopBus {
    private(set) var listener: BusServer?
    private var retry: DispatchWorkItem?
    public var active: Bool { listener != nil }

    public init() {}

    public func start(bus: Bus, port: Int, paths: StatePaths, ready: @escaping @MainActor (String?) -> Void) {
        stop()
        bus.relayConfig = paths.relayFile
        listen(bus: bus, port: port, retries: 10, ready: ready)
    }

    public func stop() {
        retry?.cancel()
        retry = nil
        listener?.stop()
        listener = nil
    }

    /// The previous app may still hold the port for a moment. Give it up to five seconds.
    private func listen(bus: Bus, port: Int, retries: Int, ready: @escaping @MainActor (String?) -> Void) {
        do {
            let server = try BusServer(port: UInt16(port)) { path, token, body in
                bus.handle(path: path, token: token, body: body)
            }
            server.deferred = { path, token, body, reply in bus.relay(path: path, token: token, body: body, reply: reply) }
            listener = server
            server.start { [weak self, weak server] error in
                guard let self, let server, listener === server else { return }
                guard let error else { ready(nil); return }
                stop()
                guard retries > 0 else {
                    ready("The bus could not listen on 127.0.0.1:\(port) (\(error)). Is another copy running?")
                    return
                }
                let work = DispatchWorkItem { [weak self] in
                    self?.listen(bus: bus, port: port, retries: retries - 1, ready: ready)
                }
                retry = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            }
        } catch {
            ready("The bus could not start on 127.0.0.1:\(port): \(error)")
        }
    }
}
