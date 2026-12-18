import Foundation

/// A reviewed change for hardware that can only hold one of the two models.
/// Everything in the request comes from one review. The supervisor must
/// reject it if the role, the old server or the destination profile changed.
struct RunnerSwitch: Sendable, Equatable {
    struct Request: Sendable, Equatable, Encodable {
        let role, profile_id, instance_id: String
        let previous_started_at: String?
        let base_revision, profile_revision: UInt64
    }

    let request: Request
    let previous: String
    let panes: [String]

    func confirmation() -> [RunnerRoles.Group] {
        let show = RunnerControl.shown
        let heading = request.role.capitalized + " · " + show(previous) + " to " + show(request.profile_id)
        var rows = [RunnerRoles.Group(heading)]
        if panes.isEmpty {
            rows.append(.init("No panes in this window or busy panes reported on the old server."))
        } else {
            rows += panes.map { .init("Using this server · " + show($0)) }
        }
        rows.append(.init("Dojo will wait for idle, stop the old server and load the new model. If the load fails, it will try to restore the previous server."))
        rows.append(.init("Open sessions need a reconnect after the switch.", [
            .init("Stay", "cancelEdit"),
            .init("Switch when they are idle", "role.switch", change: self)
        ]))
        return rows
    }
}
