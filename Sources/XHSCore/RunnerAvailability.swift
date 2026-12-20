import Foundation

/// A passive watch receives one full status followed by changes and removals.
/// Fold every frame before coalescing UI updates so a missed redraw loses no change.
protocol RunnerWatch {
    associatedtype Snapshot: Sendable
    static var topics: [String] { get }
    init(id: String)
    var snapshot: Snapshot? { get }
    mutating func receive(_ line: Data) throws
}

extension RunnerMonitor: RunnerWatch {
    static let topics = ["telemetry", "machine", "operation", "turn", "event"]
}

struct RunnerAvailability: RunnerWatch {
    static let topics = ["instance"]
    struct Server: Decodable, Sendable {
        let instance_id, state: String
        let url_here: String?
        struct Pause: Decodable, Sendable {}
        let pause: Pause?
    }
    private struct Frame: Decodable {
        let schema, id: String
        let ok: Bool?
        let event: String?
        struct Status: Decodable { let instances: [Server] }
        let result: Status?
    }
    private struct Change<T: Decodable>: Decodable { let data: T }
    private struct Removal: Decodable { let object, id: String }

    private let id: String
    private(set) var snapshot: [String: Server]?
    init(id: String) { self.id = id }

    mutating func receive(_ line: Data) throws {
        let decoder = JSONDecoder()
        let frame = try decoder.decode(Frame.self, from: line)
        guard frame.id == id, frame.schema == RunnerControl.schema else { throw RunnerMonitor.Problem.invalid }
        if snapshot == nil {
            guard frame.ok == true, frame.event == nil, let first = frame.result else { throw RunnerMonitor.Problem.invalid }
            var servers = [String: Server]()
            for server in first.instances {
                guard servers.updateValue(server, forKey: server.instance_id) == nil else { throw RunnerMonitor.Problem.invalid }
            }
            snapshot = servers
            return
        }
        switch frame.event {
        case "instance":
            let next = try decoder.decode(Change<Server>.self, from: line).data
            snapshot?[next.instance_id] = next
        case "removed":
            let removed = try decoder.decode(Change<Removal>.self, from: line).data
            guard removed.object == "instance" else { throw RunnerMonitor.Problem.invalid }
            snapshot?[removed.id] = nil
        default: throw RunnerMonitor.Problem.invalid
        }
    }

    /// The pane still points at its original port. A different listener must
    /// never receive its next message, even if resume reused the same name.
    static func hold(_ target: RunnerRoles.Target, in servers: [String: Server]?) -> String? {
        guard let id = target.instance else { return nil }
        guard let servers else { return "waiting for Runner status" }
        guard let server = servers[id] else { return "Runner was removed, reconnect the pane" }
        if server.pause != nil { return "Runner is paused" }
        guard ["serving", "unloaded", "loading"].contains(server.state) else { return "waiting for Runner to accept requests" }
        guard server.url_here.flatMap(RunnerRoles.localAPI) == target.url else { return "Runner moved, reconnect the pane" }
        return nil
    }
}
