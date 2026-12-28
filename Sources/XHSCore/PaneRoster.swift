import Foundation

/// A window's open panes live on the bus. The ones still waiting to reopen
/// reserve their names, including when a previous attempt partly succeeded.
@MainActor public final class PaneRoster {
    let bus: Bus
    public private(set) var keepingList = false
    /// The reader has reopened but some of the panes it may read have not.
    private var pendingReads: [String: Set<String>] = [:]
    private let willChange: () -> Void
    public var waiting: [SavedPane] = [] {
        willSet { willChange() }
    }

    public init(bus: Bus, willChange: @escaping () -> Void = {}) {
        self.bus = bus
        self.willChange = willChange
    }

    @discardableResult
    public func markCoordinator(_ name: String?) -> String? {
        if let trouble = bus.setCoordinator(name) { return trouble }
        waiting = waiting.map { saved in
            var pane = saved
            pane.coordinator = false
            pane.workersRestricted = false
            return pane
        }
        return nil
    }

    public struct Refusal: Error { public let reason: String }

    public struct Opening {
        public let host, name, directory: String
        public let issue: IssueLink?
    }

    public func suggestedName(for kind: HarnessKind) -> String {
        PaneNames.next(for: kind, taken: Set(bus.names).union(waiting.map(\.name)))
    }

    public func opening(_ kind: HarnessKind, host rawHost: String, name rawName: String, directory rawDirectory: String,
                        claiming saved: String? = nil, issue: IssueLink? = nil) throws(Refusal) -> Opening {
        let host = rawHost.trimmingCharacters(in: .whitespaces)
        if let issue, !issue.valid || !host.isEmpty || kind != .deshi {
            throw Refusal(reason: "Invalid plan link for this pane.")
        }
        if !host.isEmpty, !Hosts.isValid(host) {
            throw Refusal(reason: "Host is an ssh destination such as box or user@box.")
        }
        guard kind != .runner else { throw Refusal(reason: LocalRunner.refusal) }
        var directory = rawDirectory.trimmingCharacters(in: .whitespaces)
        if host.isEmpty, !directory.isEmpty {
            directory = (directory as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
                throw Refusal(reason: "No folder at \(directory).")
            }
        }
        var name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
        let live = Set(bus.names)
        var reserved = waiting.map(\.name)
        // Release just this entry. A second saved pane with the same name still owns it.
        if let saved, let index = reserved.firstIndex(of: saved) { reserved.remove(at: index) }
        if name.isEmpty { name = PaneNames.next(for: kind, taken: live.union(reserved)) }
        if let reason = nameProblem(name, live: live, reserved: reserved) { throw Refusal(reason: reason) }
        return Opening(host: host, name: name, directory: directory, issue: issue?.assigned())
    }

    public func nameProblem(_ name: String, excluding current: String) -> String? {
        nameProblem(name, live: Set(bus.names).subtracting([current]), reserved: waiting.map(\.name))
    }

    private func nameProblem(_ name: String, live: Set<String>, reserved: [String]) -> String? {
        guard PaneNames.isValid(name) else { return PaneNames.rule }
        if live.contains(name) { return "\(name) is already open." }
        if reserved.contains(name) { return "Reopen or dismiss the saved pane named \(name) first." }
        return nil
    }
}

/// Only these fields come from the desktop. Session IDs, roles and grants
/// come from the bus, where they can change during the pane's lifetime.
public protocol RestorablePane {
    var name: String { get }
    var kind: HarnessKind { get }
    var directory: String { get }
    var unrestricted: Bool { get }
    var unattended: Bool { get }
    var issue: IssueLink? { get }
}

extension SavedPane: RestorablePane {}

extension PaneRoster {
    /// Closing all panes or replacing one must never save an intermediate list.
    public func preservingList<T>(_ body: () -> T) -> T {
        let previous = keepingList
        keepingList = true
        defer { keepingList = previous }
        return body()
    }

    public func saved(_ item: some RestorablePane) -> SavedPane {
        let info = bus.info(item.name)
        return SavedPane(kind: item.kind, host: info?.host ?? "", directory: item.directory, name: item.name,
                         unrestricted: item.unrestricted, unattended: item.unattended, session: bus.sessionId(item.name),
                         coordinator: bus.coordinatorName == item.name, mayRead: info?.reads ?? [], issue: item.issue)
    }

    public func snapshot(_ items: [some RestorablePane]) -> [SavedPane] {
        let live = Set(items.map(\.name)), pending = Set(waiting.map(\.name))
        pendingReads = pendingReads.reduce(into: [:]) { kept, entry in
            let targets = entry.value.intersection(pending)
            if live.contains(entry.key), !targets.isEmpty { kept[entry.key] = targets }
        }
        let opened = items.map { item in
            var pane = saved(item)
            pane.mayRead = Set(pane.mayRead).union(pendingReads[item.name] ?? []).sorted()
            return pane
        }
        var panes = opened + waiting
        if bus.rolesEnabled && !panes.contains(where: \.coordinator) {
            for index in panes.indices { panes[index].workersRestricted = true }
        }
        return panes
    }

    public func dismiss() {
        waiting = []
        pendingReads.removeAll()
    }

    public func rename(_ name: String, to raw: String, update: (String) -> Void) -> String? {
        let new = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let problem = nameProblem(new, excluding: name) { return problem }
        return bus.rename(name, to: new) {
            pendingReads[new] = pendingReads.removeValue(forKey: name)
            updateReaders(of: name, replacement: new)
            update(new)
        }
    }

    public func closed(_ name: String) {
        pendingReads.removeValue(forKey: name)
        updateReaders(of: name, replacement: nil)
    }

    private func updateReaders(of name: String, replacement: String?) {
        for index in waiting.indices where waiting[index].mayRead.contains(name) {
            waiting[index].mayRead = waiting[index].mayRead.compactMap { $0 == name ? replacement : $0 }
        }
    }

    public func setRead(_ name: String, of target: String, allowed: Bool) -> String? {
        if bus.info(name) != nil, bus.info(target) == nil, waiting.contains(where: { $0.name == target }) {
            if allowed { pendingReads[name, default: []].insert(target) }
            else { pendingReads[name]?.remove(target) }
            return nil
        }
        let trouble = bus.setRead(name, of: target, allowed: allowed)
        if trouble == nil { pendingReads[name]?.remove(target) }
        return trouble
    }

    private func restoreRoles(_ pane: SavedPane) -> [String] {
        var errors: [String] = []
        if pane.coordinator, let trouble = bus.setCoordinator(pane.name) { errors.append(trouble) }
        for target in pane.mayRead {
            if let trouble = setRead(pane.name, of: target, allowed: true) { errors.append(trouble) }
        }
        return errors
    }

    /// Try every pane before restoring any grants. A failed pane keeps its
    /// place in the saved list and can be retried after its folder returns.
    public func reopen(_ open: (SavedPane) -> String?) -> String {
        preservingList {
            var errors = waiting.filter { $0.kind == .runner }.map { LocalRunner.notReopened($0.name) }
            waiting.removeAll { $0.kind == .runner }
            if waiting.contains(where: { $0.coordinator || $0.workersRestricted }) {
                bus.restoreWorkerLimits()
            }
            // Take the final grants after all opens, including any revocations.
            var opened = Set<String>()
            for pane in waiting {
                if let trouble = open(pane) {
                    errors.append("\(pane.name): \(trouble)")
                } else {
                    opened.insert(pane.name)
                }
            }
            let restored = waiting.filter { opened.contains($0.name) }
            waiting.removeAll { opened.contains($0.name) }
            for pane in restored {
                errors += restoreRoles(pane).map { "\(pane.name): \($0)" }
            }
            for name in pendingReads.keys.sorted() {
                for target in (pendingReads[name] ?? []).sorted() where bus.info(target) != nil {
                    if let trouble = setRead(name, of: target, allowed: true) { errors.append("\(name): \(trouble)") }
                }
            }
            return errors.joined(separator: " ")
        }
    }

    public func canReconnect(_ name: String) -> Bool {
        guard let info = bus.info(name) else { return false }
        // Remote pi starts fresh even if an extension reported a session ID.
        guard info.kind.isAgent, info.kind != .pi else { return false }
        return info.state == .exited && !info.host.isEmpty && bus.sessionId(name) != nil
    }

    public func reconnect(_ item: some RestorablePane, replace: (SavedPane) -> String?) -> String? {
        guard canReconnect(item.name) else { return nil }
        return preservingList {
            let pane = saved(item)
            let readers = bus.all.filter { $0.reads.contains(pane.name) }.map(\.name)
            if let trouble = replace(pane) {
                // Once the old terminal is gone, retain a retry just as for a partial reopen.
                if bus.info(pane.name) == nil {
                    var retry = pane
                    retry.mayRead = Set(pane.mayRead).union(pendingReads.removeValue(forKey: pane.name) ?? []).sorted()
                    waiting.append(retry)
                    for reader in readers { pendingReads[reader, default: []].insert(pane.name) }
                }
                return "\(pane.name): \(trouble)"
            }
            var errors = restoreRoles(pane)
            for reader in readers {
                if let trouble = bus.setRead(reader, of: pane.name, allowed: true) { errors.append(trouble) }
            }
            return errors.isEmpty ? nil : errors.joined(separator: " ")
        }
    }
}
