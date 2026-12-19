import Foundation

/// A window's open panes live on the bus. The ones still waiting to reopen
/// reserve their names, including when a previous attempt partly succeeded.
@MainActor public final class PaneRoster {
    private let bus: Bus
    private let willChange: () -> Void
    public var waiting: [SavedPane] = [] {
        willSet { willChange() }
    }

    public init(bus: Bus, willChange: @escaping () -> Void = {}) {
        self.bus = bus
        self.willChange = willChange
    }

    public struct Refusal: Error { public let reason: String }

    /// The window can close the panes being replaced only after every check succeeds.
    public struct Opening {
        public let host, name, directory: String
        public let replacing: [String]
        public let issue: IssueLink?
    }

    public func runnerPane(host: String) -> Bus.Info? {
        bus.all.last { $0.kind == .runner && $0.host == host && $0.state != .exited }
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
        var replacing: [String] = []
        if kind == .runner {
            guard !host.isEmpty else { throw Refusal(reason: LocalRunner.refusal) }
            if let pane = runnerPane(host: host) {
                let state = pane.state == .running ? "serving" : "starting"
                throw Refusal(reason: "Runner is already \(state) in \(pane.name) on \(host).")
            }
            replacing = bus.all.filter { $0.kind == .runner && $0.host == host && $0.state == .exited }.map(\.name)
        }
        var directory = rawDirectory.trimmingCharacters(in: .whitespaces)
        if host.isEmpty, !directory.isEmpty {
            directory = (directory as NSString).expandingTildeInPath
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory, isDirectory: &isDir), isDir.boolValue else {
                throw Refusal(reason: "No folder at \(directory).")
            }
        }
        var name = rawName.trimmingCharacters(in: .whitespaces).lowercased()
        let live = Set(bus.names).subtracting(replacing)
        var reserved = waiting.map(\.name)
        // Release just this entry. A second saved pane with the same name still owns it.
        if let saved, let index = reserved.firstIndex(of: saved) { reserved.remove(at: index) }
        if name.isEmpty { name = PaneNames.next(for: kind, taken: live.union(reserved)) }
        if let reason = nameProblem(name, live: live, reserved: reserved) { throw Refusal(reason: reason) }
        return Opening(host: host, name: name, directory: directory, replacing: replacing, issue: issue?.assigned())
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
