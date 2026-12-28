import Foundation

/// A window gathers the owner's changes for one plan at a time. Use on the window thread.
public final class ChangeBatch {
    public var transport: PushTransport?
    public var delay: Double = 5
    public var coordinator: (URL) -> String?
    public var machine: () -> String?
    public private(set) var pending: [LogEntry] = []
    private let openStore: (URL) -> Store?
    private var plan: URL?
    private var due: DispatchWorkItem?

    /// The window can supply the latest store while it still has this plan open.
    public init(config: BockaConfig, transport: PushTransport?, openStore: @escaping (URL) -> Store?) {
        self.transport = transport
        self.openStore = openStore
        coordinator = { config.coordinator(at: $0) }
        machine = { config.machine }
    }

    public func gather(_ entries: [LogEntry], plan url: URL?) {
        guard let url, transport != nil else { return }
        let owner = entries.filter { $0.actor == Actor.app }
        guard !owner.isEmpty else { return }
        if plan != nil, plan != url { flush() }
        plan = url
        pending += owner
        guard due == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        due = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// The host closes all panes on termination. There is no recipient left for a delayed batch.
    public func cancel() {
        due?.cancel()
        due = nil
        pending = []
        plan = nil
    }

    public func flush(waiting: Bool = false) {
        defer { cancel() }
        guard let plan, !pending.isEmpty, let transport, let machine = machine() else { return }
        let store = openStore(plan) ?? (try? Store.load(plan)) ?? Store()
        transport.send(Push.messages(pending, plan: plan, store: store, machine: machine, coordinator: coordinator(plan)))
        if waiting { (transport as? DojoSend)?.drain() }
    }
}
