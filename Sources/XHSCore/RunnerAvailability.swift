import Foundation

/// Subscribers select fields from one snapshot. Never poll detailed machine data for a hidden card.
protocol RunnerWatch: Sendable {
    associatedtype Snapshot: Sendable
    static var topics: [String] { get }
    static func select(_ state: RunnerStatusState) -> Snapshot?
}

enum RunnerMonitor: RunnerWatch {
    static let topics = ["telemetry", "machine", "operation", "turn", "event"]
    static func select(_ state: RunnerStatusState) -> RunnerReadings? { state.readings }
}

enum RunnerAvailability: RunnerWatch {
    typealias Server = RunnerStatusState.Instance
    static let topics = ["instance"]
    static func select(_ state: RunnerStatusState) -> [String: Server]? { state.servers }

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

/// The wire owns this store. Fold each frame once before coalescing UI updates.
final class RunnerWatchStore {
    private struct View {
        let topics: [String]
        let publish: (RunnerStatusState) -> Void
        let finish: (Error) -> Void
    }
    private var views: [UUID: View] = [:]
    private var state = RunnerStatusState(id: "")
    var ready: Bool { state.initialized }
    var topics: [String] {
        let wanted = Set(views.values.flatMap(\.topics))
        return ["role", "instance", "endpoint", "operation", "telemetry", "machine", "turn", "event"].filter(wanted.contains)
    }

    func add<M: RunnerWatch>(_ type: M.Type, key: UUID, output: AsyncThrowingStream<M.Snapshot, Error>.Continuation) {
        let view = View(topics: M.topics, publish: { state in
            if let value = M.select(state) { output.yield(value) }
        }, finish: { output.finish(throwing: $0) })
        if Set(M.topics).isSubset(of: topics) { view.publish(state) }
        views[key] = view
    }

    func remove(_ key: UUID) { views[key] = nil }

    func finish(_ error: Error) {
        for view in views.values { view.finish(error) }
        views.removeAll()
        state = RunnerStatusState(id: "")
    }

    func reset(_ id: String) { state = RunnerStatusState(id: id) }

    func receive(_ data: Data, event: String?) throws {
        try state.receive(data)
        for view in views.values where event == "removed" || event.map(view.topics.contains) ?? true {
            view.publish(state)
        }
    }
}
