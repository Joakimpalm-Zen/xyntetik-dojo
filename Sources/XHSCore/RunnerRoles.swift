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
        public var endpoint: String? = nil
        public var context: Int? = nil
        public var tools: String? = nil
        var generation: UInt64? = nil
        var started: String? = nil

        public func contextWarning(for harness: HarnessKind) -> String? {
            harness == .pi ? Self.piWarning(context) : nil
        }

        // Match contextProblem in dojo-pi.ts. Only the extension knows the
        // actual project and model overrides, so this is advice about defaults.
        static func piWarning(_ context: Int?) -> String? {
            guard let context, context > 0 else { return nil }
            if context < 8192 { return "Pi needs at least 8192 tokens" }
            guard context < 16384 + 20000 + 4096 else { return nil }
            return "Pi defaults need 40480 tokens"
        }
    }

    /// The stable local ID is unrelated to the pane name, access token or session.
    public struct Binding: Equatable, Sendable {
        public let id, name: String
        public let kind: HarnessKind
        public let target: Target
        public let busy: Bool

        public init(id: String, name: String, kind: HarnessKind, target: Target, busy: Bool) {
            self.id = id
            self.name = name
            self.kind = kind
            self.target = target
            self.busy = busy
        }
    }
    public enum Choice: Equatable, Sendable {
        /// No controller beside the app: the pane looks for a Runner as before the controller.
        case legacy
        /// The controller is there and no role is set up yet. Nothing on this computer is used by itself: the
        /// owner sets up Primary in the Runner tab.
        case unset
        case selected(Target)
        case blocked(String)
    }

    /// What to do when no model is set up for Primary: the same words in a pane and in the Runner tab.
    nonisolated public static let setupSteps = "No model is set up for Primary yet. In the Runner tab, choose a local model and select Set as default model. "
        + "Start default model can restore a previous cached choice. "
        + "For other files, open Developer/advanced options, then Manage server settings and Create profile from GGUF."
    /// The same in a pane, which has to be opened again afterwards.
    nonisolated public static let paneSetupSteps = setupSteps + " Then open this pane again."

    private let program: URL?
    private let record: URL?
    private let previousFile: URL?
    private var checkedPrevious = false
    private var connection: RunnerConnection?
    private var passive: RunnerConnection?

    private func existing(_ path: String) -> RunnerConnection {
        if let connection, !connection.ended, connection.socketPath == path { return connection }
        if let passive, !passive.ended, passive.socketPath == path { return passive }
        let new = RunnerConnection(path: path)
        passive?.quit()
        passive = new
        return new
    }
    private var ensuring: Task<Launcher.Invocation, Never>?
    private var generation = 0
    /// Called only on the main actor after a second, matching resolution.
    public var reopen: ((Binding, Target) -> Bool)?
    /// The local session ID stays in the window. It is never part of a role lookup.
    public var sessionForReview: ((Binding) -> String?)?
    private var history: RunnerHistory?
    private typealias Move = (pane: Binding, target: Target, used: UInt64?, session: String)
    private var proposed: Move?
    private var reviewed: (token: String, moves: [Move])?
    private var usage: [String: UInt64] = [:]
    private var registrations: [String: Binding] = [:]
    private var observesDelivery = false
    private var servers: [String: RunnerAvailability.Server]?
    private var deliveryWatch: Task<Void, Never>?

    public func protectDelivery(on bus: Bus) {
        observesDelivery = true
        bus.runnerHold = { [weak self] name in
            guard let self, let pane = self.registrations.values.first(where: { $0.name == name }) else { return nil }
            return RunnerAvailability.hold(pane.target, in: self.servers)
        }
    }

    private func stopObserving() {
        deliveryWatch?.cancel()
        deliveryWatch = nil
        servers = nil
    }

    /// Never start a supervisor on behalf of a queued message. A lost
    /// connection leaves delivery held until a fresh snapshot arrives.
    private func observeDelivery(_ channel: RunnerConnection) {
        guard observesDelivery else { return }
        guard registrations.values.contains(where: { $0.target.instance != nil }) else {
            stopObserving()
            return
        }
        guard deliveryWatch == nil else { return }
        deliveryWatch = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                do {
                    for try await update in channel.watch(RunnerAvailability.self) {
                        guard !Task.isCancelled, let self else { return }
                        self.servers = update
                    }
                } catch {}
                guard !Task.isCancelled else { return }
                self?.servers = nil
                guard !channel.ended else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
    public private(set) var statusLine: RunnerStatusLine?
    public private(set) var statusBadge: RunnerStatusLine.Badge?
    public private(set) var statusActionBusy = false
    public var onStatusLine: ((RunnerStatusLine?) -> Void)?
    private var statusVisible = false
    private var statusFocus: Target?
    private var statusSnapshot: RunnerStatusState?
    private var statusWatch: Task<Void, Never>?
    private var statusWatchPath: String?
    private var statusWatchEndedPath: String?

    public init(program: URL? = RunnerControl.ownProgram(), home: String? = ProcessInfo.processInfo.environment["HOME"]) {
        self.program = program
        previousFile = home.map { URL(fileURLWithPath: $0).appendingPathComponent(".dojo/runner/model") }
        record = home.map { URL(fileURLWithPath: $0).appendingPathComponent(".dojo/runner-control/roles.json") }
    }

    public struct Control: Equatable, Sendable {
        public let title: String
        let op: String
        let params: [String: String]
        let revision: UInt64?

        let change: RunnerSwitch?
        let download: RunnerDownload?

        init(_ title: String, _ op: String, _ params: [String: String] = [:], revision: UInt64? = nil,
             download: RunnerDownload? = nil, change: RunnerSwitch? = nil) {
            self.change = change
            self.download = download
            self.title = title
            self.op = op
            self.params = params
            self.revision = revision
        }
    }

    public struct Group: Equatable, Sendable {
        public let title: String
        public let actions: [Control]
        public let form: RunnerProfileForm?
        public let meter: RunnerMeter?
        public struct Comparison: Equatable, Sendable {
            public let requested, loaded: String
            public var heading = false
        }
        public let comparison: Comparison?

        init(_ title: String, _ actions: [Control] = [], form: RunnerProfileForm? = nil,
             meter: RunnerMeter? = nil, comparison: Comparison? = nil) {
            self.comparison = comparison
            self.title = title
            self.actions = actions
            self.form = form
            self.meter = meter
        }
    }

    private func channel(using helper: URL) async throws -> RunnerConnection {
        if let connection, !connection.ended { return connection }
        let epoch = generation
        // The controller waits up to 20 seconds for its predecessor. Pane restores share that wait.
        let pending = ensuring ?? Task {
            await Launcher.invoke(helper: helper, words: ["ensure", "--json"], timeout: 25, answerMax: RunnerControl.answerMax)
        }
        ensuring = pending
        let reply = await pending.value
        if ensuring == pending { ensuring = nil }
        guard generation == epoch, !Task.isCancelled else { throw Failure.invalid }
        if let connection, !connection.ended { return connection }
        guard case .response(let data, 0) = reply,
              let path = try JSONDecoder().decode(Reply.self, from: data).checked().socket else { throw Failure.invalid }
        let new = existing(path)
        passive = nil
        new.activity(Array(registrations.values), released: [])
        stopObserving()
        statusWatch?.cancel()
        statusWatch = nil
        statusWatchEndedPath = nil
        statusSnapshot = nil
        connection = new
        observeDelivery(new)
        syncStatusWatch()
        return new
    }

    /// Called only by a press in the Manage view. All writes go over the
    /// desktop connection, including starting a server for a selected role.
    func manage(_ action: Control?, form: RunnerProfileForm? = nil) async -> [Group] {
        if let action, action.op == "browse" {
            return history?.rows(action.params, at: Date()) ?? [Group("Open recent turns again.")]
        }
        history = nil
        func editor(_ draft: RunnerProfileForm, problem: String? = nil, retry: Bool = false) -> [Group] {
            let submit = draft.isHub ? Control(retry ? "Try again" : "Check model headers", "fit.check") : Control("Save profile", "profile.save")
            var buttons = [submit]
            if !draft.isHub {
                let page = draft.page
                func go(_ name: String, _ to: Int) -> Control { Control(name, "editPage", ["page": String(to)]) }
                if page > 0 { buttons.append(go("Back", page - 1)) }
                if page + 1 < RunnerProfileForm.pages.count { buttons.append(go(page == 0 ? "More" : "Next", page + 1)) }
                buttons.append(Control("Check options", "profile.options"))
            }
            buttons.append(Control("Cancel", "cancelEdit"))
            var rows = [Group(draft.title, buttons, form: draft)]
            if draft.page > 0 { rows.insert(Group(RunnerProfileForm.pages[draft.page]), at: 0) }
            if let problem { rows.insert(Group(problem), at: 0) }
            return rows
        }
        if action?.op == "editPage", var form, let page = action?.params["page"].flatMap(Int.init),
           RunnerProfileForm.pages.indices.contains(page) {
            form.page = page
            return editor(form)
        }
        let batch = reviewed
        reviewed = nil
        if let action, action.op == "previewAll" || action.op == "moveAll" {
            proposed = nil
            if action.op == "previewAll", let role = action.params["role"] { return await previewAll(role) }
            guard let batch, batch.token == action.params["token"] else { return [Group("Review the panes again.")] }
            return await moveAll(batch.moves)
        }
        if let action, action.op == "preview" || action.op == "move" {
            return await reconnect(action)
        }
        proposed = nil
        if action?.op == "confirmSwitch", let change = action?.change { return change.confirmation() }
        if let action, action.op == "hubForm" {
            return editor(RunnerProfileForm(hubModel: action.params["model"] ?? "").filled(action.params))
        }
        if action?.op == "reviewPull", let download = action?.download {
            return download.rows(answer: "", diskShort: nil, confirming: true)
        }
        if action?.op == "newProfile" { return editor(RunnerProfileForm(path: action?.params["path"] ?? "")) }
        guard let program, case .success(let helper) = RunnerControl.helper(beside: program) else {
            return [Group("The local controller is unavailable.")]
        }
        var wire: RunnerConnection?
        var receipt: [Group] = []
        statusWatchEndedPath = nil
        defer { syncStatusWatch() }
        do {
            let client = try await channel(using: helper)
            wire = client
            // No files are imported by a passive tab look. The controller checks
            // the old choice again after inventory and serializes the two saves.
            if action == nil, !checkedPrevious, let record, let previousFile,
               !FileManager.default.fileExists(atPath: record.path),
               FileManager.default.fileExists(atPath: previousFile.path) {
                checkedPrevious = true
                do {
                    receipt = try await client.ask("profile.import", [:]).previousRows()
                } catch Failure.refused(let why) {
                    receipt = [Group("Previous model unavailable · " + RunnerControl.shown(why))]
                }
            }
            if let action, action.op != "cancelEdit" {
                if action.op == "settings" {
                    let status = try await client.ask("status", [:])
                    guard let instance = status.instances?.first(where: { $0.instance_id == action.params["instance_id"] }),
                          instance.origin == "managed", instance.started_at == action.params["started_at"],
                          instance.effective?.started_at == nil || instance.effective?.started_at == instance.started_at,
                          instance.effective?.pid == nil || instance.effective?.pid == instance.pid else {
                        return [Group("The server changed. Refresh server settings to inspect its current settings.")]
                    }
                    return RunnerSettings.rows(instance.name, asked: instance.asked, effective: instance.effective,
                                               differences: instance.differences ?? [], artifact: instance.artifact,
                                               refresh: Control("Refresh settings", "settings", action.params))
                }
                if action.op == "reviewSwitch" {
                    let status = try await client.ask("status", [:])
                    let profiles = try await client.ask("profile.list", [:])
                    guard let role = action.params["role"], action.revision == status.roles?.revision,
                          let current = Self.switchSource(role, status),
                          current.instance_id == action.params["instance_id"] else {
                        return [Group("The server or role changed. Refresh server settings before switching.")]
                    }
                    return switchOptions(role, current, status, profiles.profiles ?? [])
                }
                if action.op == "history" {
                    let source = action.params.filter { ["instance_id", "endpoint_id"].contains($0.key) }
                    func request(_ limit: Int) throws -> Data {
                        var params: [String: Any] = source
                        params["limit"] = limit
                        return try JSONSerialization.data(withJSONObject: params)
                    }
                    wire = nil
                    let turns = try await client.ask("turn.list", [:], payload: request(60)).turns
                    let events = try await client.ask("event.list", [:], payload: request(200)).events
                    guard let turns, let events, let page = RunnerHistory(source: action.params, turns: turns, events: events) else {
                        throw Failure.invalid
                    }
                    history = page
                    return page.rows(at: Date())
                }
                if action.op == "profile.get" {
                    let result = try await client.ask(action.op, action.params)
                    guard let document = result.document, result.profile_id == action.params["profile_id"] else {
                        throw Failure.invalid
                    }
                    return editor(try RunnerProfileForm(document: document))
                }
                let r: Reply.Result
                if action.op == "role.switch" {
                    guard let change = action.change else { throw Failure.invalid }
                    r = try await client.ask(action.op, [:], payload: JSONEncoder().encode(change.request))
                } else if action.op == "model.pull" {
                    guard let selection = action.download else { throw Failure.invalid }
                    r = try await client.ask(action.op, [:], payload: JSONEncoder().encode(selection))
                } else if action.op == "profile.save" {
                    guard let form else { throw Failure.invalid }
                    r = try await client.ask(action.op, [:], payload: form.request())
                } else if ["profile.options", "fit.check", "inventory.list", "instance.resume", "version.list", "version.check", "version.select"].contains(action.op) {
                    // A fit refusal or cancellation does not invalidate pane registrations.
                    wire = nil
                    if action.op == "profile.options", var form {
                        let check = try await client.ask(action.op, [:], payload: form.optionsRequest())
                        guard let fields = check.fields, let problems = check.problems else { throw Failure.invalid }
                        form.checked(fields)
                        var messages = problems.map { Group(RunnerControl.shown($0.field + " · " + $0.reason)) }
                        for field in fields {
                            if field.available != "yes", let reason = field.reason {
                                messages.append(Group(RunnerControl.shown(field.field + " · " + field.available + " · " + reason)))
                            }
                            for choice in field.choices ?? [] where choice.available == "no" {
                                messages.append(Group(RunnerControl.shown(field.field + " · " + choice.value + " · " + (choice.reason ?? "Unavailable"))))
                            }
                        }
                        let fit = RunnerControl.shown(check.fit_answer ?? "unknown")
                        return editor(form, problem: "Last check · fit " + fit + " · nothing saved") + messages
                    } else if action.op == "fit.check", let form, form.isHub {
                        r = try await client.checkHeaders(form.request())
                    } else {
                        r = try await client.ask(action.op, action.params)
                    }
                } else {
                    r = try await client.ask(action.op, action.params, revision: action.revision)
                }
                switch action.op {
                case "profile.save":
                    let id = r.profile_id ?? ""
                    receipt = [Group("Saved " + RunnerControl.shown(id) + ". Running instances have not changed.",
                                     [Control("Estimate profile memory", "fit.check", ["profile_id": id])])]
                case "version.list", "version.check", "version.select": receipt = try r.versionRows()
                case "inventory.list": receipt = try r.inventory()
                case "fit.check":
                    if let form, form.isHub, let model = form.fields.first?.value.trimmingCharacters(in: .whitespacesAndNewlines) {
                        receipt = try r.fitReport(model)
                        receipt += r.downloadRows(for: model)
                        if r.answer == "incomplete" { receipt += editor(form, retry: true) }
                    } else {
                        receipt = try r.fitReport(action.params["profile_id"] ?? "")
                    }
                default:
                    let op = r.wait ?? r.operation_id
                    receipt = [Group(op.map { "Operation " + RunnerControl.shown($0) + " requested. Check progress below." }
                                     ?? "Controller accepted the change.")]
                }
            }
            wire = client
            let status = try await client.ask("status", [:])
            let list = try await client.ask("profile.list", [:])
            return receipt + Self.controls(status, profiles: list.profiles ?? []) + reconnectRows()
        } catch {
            if let invalid = error as? RunnerProfileForm.Invalid {
                if var form {
                    form.reveal(invalid.field)
                    return editor(form, problem: invalid.message)
                }
                return [Group(invalid.message)]
            }
            if case Failure.refused(let why) = error {
                if let form { return editor(form, problem: RunnerControl.shown(why)) }
                return receipt + [Group(RunnerControl.shown(why))]
            }
            if wire === connection, wire?.ended == true { connection = nil }
            return [Group("Cannot confirm controller status. Refresh before trying again.")]
        }
    }

    private static func switchSource(_ role: String, _ status: Reply.Result) -> Reply.Instance? {
        let bindings = status.roles?.roles
        let primary = role == "primary"
        guard primary || role == "helper",
              !primary || status.local_override?.takesPrimary != true,
              let old = (primary ? bindings?.primary : bindings?.helper)?.profile_id,
              old != (primary ? bindings?.helper : bindings?.primary)?.profile_id,
              status.operations?.contains(where: { $0.kind == "switch" && !$0.finished }) != true else { return nil }
        let matches = (status.instances ?? []).filter {
            $0.profile == old && $0.override == nil && !["stopped", "failed"].contains($0.state)
        }
        guard matches.count == 1, let instance = matches.first, instance.started_by == "desktop",
              instance.origin == "managed", instance.pause == nil, instance.operation_id == nil,
              ["serving", "unloaded"].contains(instance.state) else { return nil }
        return instance
    }

    private func switchOptions(_ role: String, _ current: Reply.Instance, _ status: Reply.Result,
                               _ profiles: [Reply.Profile]) -> [Group] {
        guard let old = current.profile, let revision = status.roles?.revision else { return [] }
        let local = registrations.values.filter { $0.target.instance == current.instance_id }.map(\.name)
        let panes = Set(local).union(current.bound_panes ?? []).union(current.busy_panes ?? []).sorted()
        let rows = profiles.compactMap { p -> Group? in
            guard p.profile_id != old, let version = p.revision, p.error == nil,
                  status.instances?.contains(where: {
                      $0.profile == p.profile_id && $0.override == nil && ($0.pause != nil || !["stopped", "failed"].contains($0.state))
                  }) != true else { return nil }
            let request = RunnerSwitch.Request(role: role, profile_id: p.profile_id, instance_id: current.instance_id,
                                               previous_started_at: current.started_at,
                                               base_revision: revision, profile_revision: version)
            let change = RunnerSwitch(request: request, previous: old, panes: panes)
            return Group(RunnerControl.shown(p.profile_id), [Control("Review", "confirmSwitch", change: change)])
        }
        return [Group(rows.isEmpty ? "No other idle profile is available." : "Choose a profile to load after stopping the old server.",
                      [Control("Cancel", "cancelEdit")])] + rows
    }

    private static func controls(_ status: Reply.Result, profiles: [Reply.Profile]) -> [Group] {
        let show = RunnerControl.shown
        var rows: [Group] = []
        let bindings = status.roles?.roles
        if let revision = status.roles?.revision {
            let local = status.local_override
            for (name, binding) in [("primary", bindings?.primary), ("helper", bindings?.helper)] {
                let profile = binding?.profile_id
                let endpoint = binding?.endpoint_id
                if name == "primary", let local, local.takesPrimary {
                    var options: [Control] = []
                    if local.state == "active" { options.append(Control("Start", "role.resolve", ["role": name], revision: revision)) }
                    if let action = local.action { options.append(action) }
                    rows.append(Group(local.lines[0], options))
                    rows += local.lines.dropFirst().map { Group($0) }
                    if local.saved_present == true { rows.append(Group("Cannot turn off while local.saved exists. Both files are kept.")) }
                    if let other = profile ?? endpoint { rows.append(Group("Primary when off · " + show(other))) }
                    continue
                }
                let what = profile ?? endpoint ?? (name == "primary" ? "Choose a profile below" : "Uses Primary")
                var choices: [Control] = []
                if profile != nil { choices.append(Control("Start", "role.resolve", ["role": name], revision: revision)) }
                if let source = switchSource(name, status) {
                    choices.append(Control("Review switch", "reviewSwitch", ["role": name, "instance_id": source.instance_id], revision: revision))
                }
                if binding != nil && name == "helper" {
                    choices.append(Control("Use Primary", "role.clear", ["role": "helper"], revision: revision))
                }
                rows.append(Group(name.capitalized + " · " + show(what), choices))
            }
            func assign(_ key: String, _ id: String) -> [Control] {
                ["primary", "helper"].map { Control("Use for " + $0.capitalized, "role.set", ["role": $0, key: id], revision: revision) }
            }
            if let local, local.state == "saved", let action = local.action {
                rows.append(Group(local.lines[0], [action]))
            }
            if bindings?.primary != nil || local?.state == "active" {
                for (harness, role) in [("pi", status.roles?.harness_roles?.pi), ("deshi", status.roles?.harness_roles?.deshi)] {
                    let next = role == "helper" ? "primary" : "helper"
                    rows.append(Group("\(harness.capitalized) · \(show(role ?? "primary"))",
                                      [Control("Switch to " + next.capitalized, "role.default",
                                               ["harness": harness, "role": next], revision: revision)]))
                }
            }
            rows.append(Group("Saved profiles · changes apply to new panes"))

            for p in profiles {
                let label = show(p.profile_id)
                let params = ["profile_id": p.profile_id]
                let actions = assign("profile_id", p.profile_id) +
                    [Control("Estimate profile memory", "fit.check", params), Control("Edit profile", "profile.get", params)]
                rows.append(p.error == nil ? Group(label, actions) : Group(label + " · invalid profile"))
            }
            rows.append(Group("Local GGUF file", [Control("Create profile from GGUF", "newProfile")]))
            for e in status.endpoints ?? [] {
                rows.append(Group(show(e.name) + " · attached, managed elsewhere", assign("endpoint_id", e.endpoint_id)))
            }
        } else {
            rows.append(Group("Cannot read the configured roles."))
        }
        rows.append(Group("Runner on this computer", [Control("Manage Runner versions", "version.list"),
                                                       Control("Check a Hugging Face model", "hubForm")]))
        var seenSwitches = Set<String>()
        for op in (status.operations ?? []).reversed() where op.kind == "switch" {
            guard let role = op.target, seenSwitches.insert(role).inserted else { continue }
            let prefix = show(role.capitalized) + " switch · "
            let waiting = (op.waiting_for ?? []).map(show)
            let cancel = Control("Cancel", "operation.cancel", ["operation_id": op.operation_id])
            let cancellable = ["queued", "waiting", "draining"].contains(op.phase)
            rows.append(Group(prefix + show(op.phase) + (waiting.isEmpty ? "" : " for " + waiting.joined(separator: ", ")),
                              cancellable ? [cancel] : []))
            if let error = op.error { rows.append(Group(show(error.message))) }
            let recovery = op.error?.details?.`switch`
            switch recovery?.rollback {
            case "restored": rows.append(Group("The previous server was restored."))
            case "failed":
                rows.append(Group("Dojo could not restore the previous server."))
                if let cleanup = recovery?.cleanup_error {
                    rows.append(Group("The new server may still be running. Check its status before restarting."))
                    if let reason = cleanup.message { rows.append(Group(show(reason))) }
                } else if let reason = recovery?.restore_error?.message {
                    rows.append(Group(show(reason)))
                }
            default: break
            }
            if op.phase == "done" { rows.append(Group("Review reconnect for the open panes below.")) }
        }
        for op in status.operations ?? [] where op.kind == "install" || op.kind == "pull" {
            let pull = op.kind == "pull"
            let target = show(op.target ?? "Runner")
            var line = (pull ? "Download " : "Install ") + target + " · " + show(op.phase)
            if let progress = op.progress {
                line += " · " + String(progress.done_bytes)
                if let total = progress.total_bytes { line += " of " + String(total) }
                line += " bytes"
            }
            if let error = op.error { line += " · " + show(error.message) }
            let cancel = Control("Cancel", "operation.cancel", ["operation_id": op.operation_id])
            rows.append(Group(line, ["queued", "fetching"].contains(op.phase) ? [cancel] : []))
            if pull, op.phase == "done" {
                rows.append(op.result?.row() ?? Group("Unverified download · no verification result."))
            } else if pull, op.error?.code == "model_changed" {
                rows.append(Group("Selection changed. Check the current revision before downloading again.",
                                  [Control("Check again", "hubForm", ["model": op.target ?? ""])]))
            } else if pull, op.phase == "cancelled" {
                rows.append(Group("Any partial files remain in the local cache."))
            }
        }
        rows.append(Group("Local activity and memory", [Control("Monitor live usage", "live")]))
        for instance in status.instances ?? [] {
            var actions = [Control("View recent requests", "history", ["instance_id": instance.instance_id, "name": instance.name])]
            if instance.origin == "managed", let start = instance.started_at,
               instance.asked != nil || instance.effective != nil || instance.artifact != nil {
                actions.append(Control("View loaded settings", "settings", ["instance_id": instance.instance_id, "started_at": start]))
            }
            rows.append(Group(show(instance.name), actions))
        }
        for endpoint in status.endpoints ?? [] {
            rows.append(Group(show(endpoint.name), [Control("View recent requests", "history", ["endpoint_id": endpoint.endpoint_id, "name": endpoint.name])]))
        }
        rows.append(Group("Runner cache on this computer", [Control("Inspect cached files", "inventory.list")]))
        for i in status.instances ?? [] {
            let id = ["instance_id": i.instance_id]
            var actions: [Control] = []
            let state = i.pause != nil && i.state == "stopped" ? "paused" : show(i.state)
            let displaced = i.displaced_since != nil && i.started_by == "desktop" && i.pause == nil
            if let op = status.operations?.first(where: { $0.operation_id == i.operation_id }),
               !["done","cancelled","failed"].contains(op.phase) {
                let cancellable = op.kind == "stop" ? op.phase == "draining" : ["queued", "waiting", "draining"].contains(op.phase)
                if cancellable {
                    actions.append(Control("Cancel", "operation.cancel", ["operation_id": op.operation_id]))
                }
                if displaced && op.kind == "stop" && !actions.isEmpty {
                    rows.append(Group("Cancelling keeps " + show(i.name) + " running under your control, even after Dojo quits."))
                }
                let waits = (op.waiting_for ?? []).map(show)
                rows.append(Group(show(i.name) + " · " + show(op.phase) + (waits.isEmpty ? "" : " for " + waits.joined(separator: ", ")), actions))
                continue
            }
            if i.pause != nil {
                actions.append(Control("Resume server", "instance.resume", id))
            } else if ["serving", "unloaded", "loading"].contains(i.state) {
                actions = [Control("Pause when idle", "instance.pause", id), Control("Restart server", "instance.restart", id),
                           Control("Stop server", "instance.stop", id)]
            }
            rows.append(Group("\(show(i.name)) · \(state) · started by \(show(i.started_by))", actions))
            if i.warnings?.contains("context_may_page") == true {
                rows.append(Group("No automatic context fit in memory. This server may page to disk."))
            }
            if displaced {
                let names = (i.bound_panes ?? []).map(show).sorted()
                if names.isEmpty {
                    rows.append(Group(show(i.name) + " will stop after a quiet period if it stays unused."))
                } else {
                    rows.append(Group(show(i.name) + " stays running for " + names.joined(separator: ", ") + "."))
                }
            }
            if let actual = i.override {
                rows.append(Group("Override at start · " + show(actual.file ?? "unknown")))
                if i.restart_needed?.contains("local_override") == true {
                    rows.append(Group("The override changed. This instance still uses its previous settings."))
                }
            }
            if i.restart_needed?.contains("version") == true {
                rows.append(Group("Restart to use the selected Runner version."))
            }
            if let reason = i.failure?.message ?? i.pause?.release?.message { rows.append(Group(show(reason))) }
        }
        return rows
    }

    public func resolve(_ kind: HarnessKind, stillOpen: () -> Bool, loading: (String) -> Void) async -> Choice {
        guard kind == .pi || kind == .deshi else { return .legacy }
        guard let record else { return .legacy }
        var info = stat()
        if lstat(record.path, &info) != 0 {
            guard errno == ENOENT else { return .blocked("Cannot read the Runner roles.") }
            // An override can be Primary before any profile exists. A build without
            // the controller still uses the original launcher.
            guard let local = previousFile?.deletingLastPathComponent().appendingPathComponent("local"),
                  let program, RunnerControl.helper(beside: program) != nil else { return .legacy }
            if lstat(local.path, &info) != 0 {
                return errno == ENOENT ? .unset : .blocked("Cannot read the local override.")
            }
        } else if info.st_mode & S_IFMT != S_IFREG || info.st_uid != getuid() || info.st_nlink != 1 {
            return .blocked("Check the local Runner roles file.")
        }
        guard let program, case .success(let helper) = RunnerControl.helper(beside: program) else {
            return .blocked("Check the local Runner roles file and the controller beside Dojo.")
        }
        let epoch = generation
        func active() -> Bool { epoch == generation && stillOpen() && !Task.isCancelled }
        loading("Connecting to Runner")
        var wire: RunnerConnection?
        statusWatchEndedPath = nil
        defer { syncStatusWatch() }
        do {
            let channel = try await channel(using: helper)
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
                guard (result.instance_id != nil) != (result.endpoint_id != nil) else { throw Failure.invalid }
                return .selected(Target(url: url, model: model, role: role, instance: result.instance_id,
                                        endpoint: result.endpoint_id, context: result.target?.context,
                                        tools: result.target?.tool_protocol, generation: result.target?.load_generation,
                                        started: result.target?.started_at))
            }
            return .blocked(active() ? "Runner took too long to start." : "Launch cancelled.")
        } catch Failure.refused(let message) {
            return .blocked(message == Self.setupSteps ? Self.paneSetupSteps : RunnerControl.shown(message))
        } catch {
            if wire === connection, wire?.ended == true { connection = nil }
            return .blocked("Cannot reach the configured Runner role. Check the Runner tab.")
        }
    }

    /// The Runner tab's Start Primary, one explicit click and the only start of a Runner on this computer that
    /// the window offers outside Manage. With no role set up, the previous picker's model is restored first, as
    /// the first Manage does. With still no Primary, it says how to set one up, above the Manage controls.
    func startPrimary() async -> [Group] {
        history = nil
        proposed = nil
        guard let program, case .success(let helper) = RunnerControl.helper(beside: program) else {
            return [Group("The local controller is unavailable.")]
        }
        var wire: RunnerConnection?
        var receipt: [Group] = []
        statusWatchEndedPath = nil
        defer { syncStatusWatch() }
        do {
            let client = try await channel(using: helper)
            wire = client
            if let record, let previousFile, !FileManager.default.fileExists(atPath: record.path),
               FileManager.default.fileExists(atPath: previousFile.path) {
                checkedPrevious = true
                do {
                    receipt = try await client.ask("profile.import", [:]).previousRows()
                } catch Failure.refused(let why) {
                    receipt = [Group("Previous model unavailable · " + RunnerControl.shown(why))]
                }
            }
            let status = try await client.ask("status", [:])
            let primary = status.roles?.roles?.primary
            let local = status.local_override
            let ready = local?.takesPrimary == true ? local?.state == "active" : (primary?.profile_id ?? primary?.endpoint_id) != nil
            guard ready, let revision = status.roles?.revision else {
                let list = try await client.ask("profile.list", [:])
                let why = local?.takesPrimary == true ? [] : [Group(Self.setupSteps)]
                return receipt + why + Self.controls(status, profiles: list.profiles ?? [])
            }
            let started = try await client.ask("role.resolve", ["role": "primary"], revision: revision)
            if let id = started.wait, !id.isEmpty {
                receipt.append(Group("Starting Primary. Operation " + RunnerControl.shown(id) + " requested. Check progress below."))
            } else {
                receipt.append(Group("Primary is serving" + (started.url.map { " at " + RunnerControl.shown($0) } ?? "") + "."))
            }
            let after = try await client.ask("status", [:])
            let list = try await client.ask("profile.list", [:])
            return receipt + Self.controls(after, profiles: list.profiles ?? []) + reconnectRows()
        } catch Failure.refused(let why) {
            return receipt + [Group(RunnerControl.shown(why))]
        } catch {
            if wire === connection, wire?.ended == true { connection = nil }
            return [Group("Cannot confirm controller status. Refresh before trying again.")]
        }
    }

    private func reconnectRows() -> [Group] {
        guard reopen != nil else { return [] }
        var rows: [Group] = []
        for role in ["primary", "helper"] {
            let count = registrations.values.filter { $0.target.role == role }.count
            if count > 1 {
                rows.append(Group(role.capitalized + " · " + String(count) + " panes",
                                  [Control("Review all", "previewAll", ["role": role])]))
            }
        }
        return rows + registrations.values.sorted { $0.name < $1.name }.map { pane in
            let current = pane.target.role.capitalized + " · " + RunnerControl.shown(pane.target.model)
            let label = RunnerControl.shown(pane.name) + " · " + current
            return Group(label, [Control("Review reconnect", "preview", ["id": pane.id])])
        }
    }

    static func changeNote(from pane: Binding, to next: Target, used: UInt64?) -> String {
        var lines = [RunnerControl.shown(pane.name) + " · " + RunnerControl.shown(pane.target.model) +
                     " to " + next.role.capitalized + " · " + RunnerControl.shown(next.model)]
        if pane.target.model != next.model { lines.append("The next turn reads the session again.") }
        if let size = next.context {
            if let used, used > UInt64(max(0, size)) {
                lines.append("Last turn used \(used) tokens. The new limit is \(size). The session needs compaction.")
            } else if let previous = pane.target.context, previous > size {
                lines.append("Context drops from \(previous) to \(size) tokens. The session may need compaction.")
            } else { lines.append("Context: \(size) tokens.") }
        } else { lines.append("Context limit unknown.") }
        if let warning = next.contextWarning(for: pane.kind) {
            lines.append(warning + ". Check the context and Pi’s compaction settings.")
        }
        if used == nil { lines.append("Session size unknown.") }
        if next.tools == nil { lines.append("Tool support unknown.") }
        lines.append("Reopen the same session when idle?")
        return lines.joined(separator: " ")
    }

    /// Only panes in this review can move. A late arrival or a replacement session
    /// should never inherit a decision made for the old pane.
    private func previewAll(_ role: String) async -> [Group] {
        let panes = registrations.values.filter { $0.target.role == role }.sorted { $0.name < $1.name }
        var moves: [Move] = []
        var rows: [Group] = []
        for pane in panes {
            guard !Task.isCancelled else { return [] }
            guard let current = registrations[pane.id], current.target == pane.target, current.name == pane.name else {
                rows.append(Group(RunnerControl.shown(pane.name) + " changed. Review it separately."))
                continue
            }
            let result = await reconnect(Control("Review", "preview", ["id": pane.id]))
            if let move = proposed {
                moves.append(move)
                rows.append(Group(Self.changeNote(from: move.pane, to: move.target, used: move.used)))
                proposed = nil
            } else if let why = result.first {
                rows.append(Group(RunnerControl.shown(pane.name) + " · " + why.title))
            }
        }
        guard !Task.isCancelled, !moves.isEmpty else { return rows + reconnectRows() }
        let token = UUID().uuidString
        reviewed = (token, moves)
        let question = moves.count == 1 ? "Move the reviewed pane after its turn?"
            : "Move " + String(moves.count) + " reviewed panes, one at a time after their turns?"
        rows.append(Group(question,
                          [Control("Stay", "cancelEdit"), Control("Reconnect all", "moveAll", ["token": token])]))
        return rows
    }

    private func moveAll(_ moves: [Move]) async -> [Group] {
        var rows: [Group] = []
        for move in moves {
            guard !Task.isCancelled else { break }
            let pane = move.pane
            let name = RunnerControl.shown(pane.name)
            guard let current = registrations[pane.id], current.target == pane.target, current.name == pane.name,
                  current.kind == pane.kind, sessionForReview?(current) == move.session else {
                rows.append(Group(name + " changed. Review it again."))
                continue
            }
            var started = false
            let result = await reconnect(Control("Move", "move", ["id": pane.id]), reviewedMove: move) { started = true }
            if !started {
                let reason = proposed == nil ? result.first?.title : "The selection changed. Review it again."
                proposed = nil
                rows.append(Group(name + " · " + (reason ?? "Stayed on its server.")))
                continue
            }
            // The native window reopens the session from the old process's exit
            // callback. Observe the new binding before asking it to move another.
            let deadline = ContinuousClock.now.advanced(by: .seconds(15))
            while (registrations[pane.id] == nil || registrations[pane.id]?.target == pane.target),
                  ContinuousClock.now < deadline {
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { return [] }
            }
            guard let updated = registrations[pane.id], updated.target == move.target,
                  updated.name == pane.name, sessionForReview?(updated) == move.session else {
                rows.append(Group("Could not confirm the new connection for " + name + ". Remaining panes stayed in place."))
                break
            }
            rows.append(Group("Reconnected " + name + " · " + RunnerControl.shown(move.target.model)))
        }
        return rows + reconnectRows()
    }

    private func reconnect(_ action: Control, reviewedMove: Move? = nil, didStart: () -> Void = {}) async -> [Group] {
        let saved = reviewedMove ?? proposed
        proposed = nil
        guard let id = action.params["id"], let pane = registrations[id], let reopen else {
            return [Group("This pane is no longer connected.")]
        }
        guard let session = sessionForReview?(pane), !session.isEmpty else {
            return [Group("The pane needs a saved session before it can move.")] + reconnectRows()
        }
        if action.op == "move" {
            while let current = registrations[id], current.busy, current.target == pane.target, current.name == pane.name,
                  sessionForReview?(current) == session {
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return [] }
            }
            guard !Task.isCancelled, registrations[id]?.target == pane.target, sessionForReview?(pane) == session else { return [Group("The pane changed. Review it again.")] }
        }
        let choice = await resolve(pane.kind, stillOpen: { self.registrations[id]?.target == pane.target }, loading: { _ in })
        guard let current = registrations[id], current.target == pane.target, current.name == pane.name,
              sessionForReview?(current) == session else {
            return [Group("The pane changed. Review it again.")]
        }
        switch choice {
        case .legacy, .unset: return [Group("No local role is configured. The pane stays on its server.")]
        case .blocked(let why): return [Group(why)]
        case .selected(let next):
            if next.tools == "none" { return [Group("This model does not support tools. The pane stays on its server.")] }
            if next == pane.target { return [Group("This pane already uses the selected Runner.")] }
            let used = usage[id]
            let newRisk = used.map { $0 > UInt64(max(0, next.context ?? Int.max)) } ?? false
            if action.op == "move", let (before, shown, seen, original) = saved,
               original == session, before.id == id, before.target == current.target,
               !Task.isCancelled, (!newRisk || seen == used),
               before.name == current.name, shown == next {
                guard !current.busy, reopen(current, next) else {
                    return [Group("The pane needs a saved session, an idle turn and an empty input. Review again when ready.")] + reconnectRows()
                }
                didStart()
                return [Group("Reconnecting " + RunnerControl.shown(current.name) + " with the same session.")]
            }
            proposed = (current, next, used, session)
            let note = (action.op == "move" ? "The selection changed. " : "") + Self.changeNote(from: pane, to: next, used: used)
            return [Group(note, [Control("Stay", "cancelEdit"), Control(current.busy ? "Move after this turn" : "Move session", "move", ["id": id])])]
        }
    }

    /// Reconcile on the same connection as desktop.hello. The server drops all
    /// its registrations when this window disconnects, including on a crash.
    public func activity(_ snapshot: @autoclosure () -> [Binding]) {
        guard connection != nil || !registrations.isEmpty else { return }
        let current = Dictionary(uniqueKeysWithValues: snapshot().map { ($0.id, $0) })
        guard current != registrations else { return }
        let changed = current.values.filter { registrations[$0.id] != $0 }
        let released = registrations.keys.filter { current[$0] == nil }
        for id in released { usage[id] = nil }
        registrations = current
        guard let channel = connection else {
            if current.isEmpty { stopObserving() }
            return
        }
        channel.activity(changed, released: released)
        observeDelivery(channel)
        publishStatusLine()
    }

    public func report(_ data: Data, from name: String) {
        guard let pane = registrations.values.first(where: { $0.name == name }) else { return }
        if let turn = try? JSONDecoder().decode(RunnerTurn.self, from: data), turn.ended_at != nil, let used = turn.tokensUsed {
            usage[pane.id] = used
        }
        connection?.report(data, pane: pane.id)
    }

    func waitingForTurn(_ choice: Control?) -> Bool {
        if choice?.op == "moveAll" { return reviewed != nil }
        guard choice?.op == "move", let id = choice?.params["id"] else { return false }
        return registrations[id]?.busy == true
    }

    func readings() -> AsyncThrowingStream<RunnerReadings, Error>? {
        connection?.watch(RunnerMonitor.self)
    }

    // MARK: the Runner tab's card

    /// The readings of the supervisor that the passive look found, on the socket it named. A connection there
    /// watches and nothing more: with no supervisor there, nobody answers, and nothing is started.
    func passiveReadings(socket: String) -> AsyncThrowingStream<RunnerReadings, Error> {
        existing(socket).watch(RunnerMonitor.self)
    }

    /// On opening the tab we know the running supervisor's socket. Only the explicit
    /// Load local models button may create a controller when there is none.
    func listLocal(runningSocket: String? = nil, useEarlier: Bool = false) async -> Checked<RunnerLocal.Listed> {
        do {
            let client: RunnerConnection
            if let runningSocket {
                client = existing(runningSocket)
            } else {
                guard let program, case .success(let helper) = RunnerControl.helper(beside: program) else {
                    return .failure("The local controller is unavailable.")
                }
                // A controller upgrade can leave both the desktop connection and its
                // socket path obsolete. Check the existing channel before copying its
                // path. Only an explicit list may ensure a replacement, never a watch.
                if let current = connection {
                    let epoch = generation
                    do {
                        _ = try await current.ask("status", [:], desktop: false)
                    } catch Failure.refused(let why) {
                        throw Failure.refused(why)
                    } catch {
                        if connection === current, current.ended { connection = nil }
                    }
                    guard epoch == generation, !Task.isCancelled else { throw Failure.invalid }
                }
                client = try await channel(using: helper)
            }
            let (status, raw) = try await client.catalogue(useEarlier: runningSocket == nil && useEarlier)
            return .success(.init(choices: raw, primary: Self.primary(status)))
        } catch Failure.refused(let why) {
            if why.contains("no operation") && why.contains("model.choices") {
                return .failure("An older controller is still running. Once its servers are idle, run dojo runner shutdown in a terminal, then reload the local model list.")
            }
            return .failure(RunnerControl.shown(why))
        } catch {
            return .failure("Cannot list models. Refresh the controller status and try again.")
        }
    }

    /// Primary again, after a press changed it: on the connection that Load local models made, never a new one.
    func localPrimary() async -> RunnerLocal.Primary? {
        guard let connection, let status = try? await connection.ask("status", [:]) else { return nil }
        return Self.primary(status)
    }

    var connectedSocket: String? { connection?.socketPath }

    /// The catalog button submits only the reviewed revision and files.
    /// The normal watch follows the operation, including after a desktop restart.
    func requestDownload(_ selection: RunnerDownload) async -> Checked<String> {
        do {
            guard let connection else { return .failure("Reconnect the controller to download.") }
            let reply = try await connection.ask("model.pull", [:], payload: JSONEncoder().encode(selection))
            guard let id = reply.operation_id, !id.isEmpty else { throw Failure.invalid }
            return .success(id)
        } catch let invalid as RunnerProfileForm.Invalid {
            return .failure(invalid.message)
        } catch Failure.refused(let why) {
            return .failure(RunnerControl.shown(why))
        } catch {
            return .failure("Download request could not be confirmed. Refresh to check its status.")
        }
    }

    func cancelDownload(_ id: String) async -> String? {
        guard let connection else { return "Reconnect Runner to cancel this download." }
        do {
            _ = try await connection.ask("operation.cancel", ["operation_id": id])
            return nil
        } catch Failure.refused(let why) { return RunnerControl.shown(why) }
        catch { return "Could not confirm cancellation. Check transfer progress." }
    }

    func verifyCatalog(_ item: RunnerCatalogModel, browser: RunnerBrowser, cuda: Bool) async -> RunnerBrowser.Result {
        guard let program, case .success(let helper) = RunnerControl.helper(beside: program),
              let connection = try? await channel(using: helper) else {
            return .init(detail: "Reconnect the controller to check this model.")
        }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["model": item.spec, "preview": browser.settings(cuda: cuda)])
            let answer = try await connection.checkHeaders(body)
            return browser.checked(item, cuda: cuda, question: answer.question, preview: answer.raw.flatMap(RunnerLocal.decodePreview),
                                   downloadBytes: answer.download_bytes, diskShort: answer.disk_short == true)
        } catch Failure.refused(let why) {
            return .init(detail: RunnerControl.shown(why))
        } catch {
            return .init(detail: "Could not read the model headers.")
        }
    }

    /// Only a deliberate choice or fit check needs a desktop connection.
    func previewLocal(_ question: [String: Any]) async -> Checked<Data> {
        guard let program, case .success(let helper) = RunnerControl.helper(beside: program),
              let connection = try? await channel(using: helper) else {
            return .failure("The connection to the local controller ended. Refresh the local model list.")
        }
        do {
            let payload = try JSONSerialization.data(withJSONObject: question)
            let answer = try await connection.ask("fit.preview", [:], payload: payload, desktop: false)
            guard let raw = answer.raw else { throw Failure.invalid }
            return .success(raw)
        } catch Failure.refused(let why) {
            return .failure(RunnerControl.shown(why))
        } catch is CancellationError {
            return .failure("The question was given up.")
        } catch {
            return .failure("the local controller did not answer as expected")
        }
    }

    enum LocalUse { case primary, run, link }

    /// The three actions share profile creation. Only a deliberate change
    /// of default can write the roles file.
    func saveLocal(reuse: String?, checked: UInt64?, newName: String?, path: String, context: RunnerLocal.Context,
                   revision: UInt64, cudaOptIn: Bool = false, extendedContext: Bool = false, use: LocalUse = .primary) async -> Checked<String> {
        guard let connection else { return .failure("The connection to the local controller ended. Refresh the local model list.") }
        do {
            if let reuse, let refusal = try await changed(reuse, since: checked, on: connection) { return .failure(refusal) }
            var id = reuse
            if id == nil, let newName {
                guard path.hasPrefix("/"), !path.contains("="), path.rangeOfCharacter(from: .controlCharacters) == nil else {
                    return .failure("This model's path cannot be saved in a profile from here. Use Developer/advanced options.")
                }
                var server: [String: Any] = ["slots": 1]
                if cudaOptIn { server["inkling2_cuda"] = true }
                if extendedContext { server["qwen4_extended_context"] = true }
                switch context {
                case .auto: server["context"] = ["mode": "auto"]
                case .tokens(let n): server["context"] = ["mode": "fixed", "tokens": n] as [String: Any]
                }
                let doc: [String: Any] = ["schema": "dojo.runner.profile.v1", "profile_id": newName, "model": ["path": path], "server": server]
                let saved = try await connection.ask("profile.save", [:], payload: JSONSerialization.data(withJSONObject: ["profile": doc]))
                id = saved.profile_id ?? newName
            }
            guard let id else { return .failure("No profile to make Primary.") }
            switch use {
            case .primary:
                _ = try await connection.ask("role.set", ["role": "primary", "profile_id": id], revision: revision)
            case .run:
                _ = try await connection.ask("instance.start", ["name": id, "profile": id])
            case .link: break
            }
            return .success(id)
        } catch let invalid as RunnerProfileForm.Invalid {
            return .failure(invalid.message)
        } catch Failure.refused(let why) {
            return .failure(RunnerControl.shown(why))
        } catch {
            return .failure("Cannot confirm the save. Refresh the local model list to see what was saved.")
        }
    }

    /// Why a saved profile is not the one whose fit was checked: gone, unreadable, or at another revision. Nil when
    /// it is the same.
    private func changed(_ profile: String, since checked: UInt64?, on connection: RunnerConnection) async throws -> String? {
        let list = try await connection.ask("profile.list", [:])
        let name = RunnerControl.shown(profile)
        guard let now = list.profiles?.first(where: { $0.profile_id == profile }), now.error == nil else {
            return "Profile " + name + " is gone or cannot be read. Refresh the local model list."
        }
        guard let checked, now.revision == checked else {
            return "Profile " + name + " changed since its fit was checked. Check fit again."
        }
        return nil
    }

    /// The card's Start Primary, one explicit press: only while Primary is still the profile whose fit was checked,
    /// at the revision checked, and then by the roles' revision. Its server, if one is up, loads its model again.
    func startLocal(profile: String, checked: UInt64?) async -> Checked<String> {
        guard let connection else { return .failure("The connection to the local controller ended. Refresh the local model list.") }
        do {
            let status = try await connection.ask("status", [:])
            guard status.local_override?.takesPrimary != true, status.roles?.roles?.primary?.profile_id == profile,
                  let revision = status.roles?.revision else {
                return .failure("Primary changed since its fit was checked. Refresh the local model list.")
            }
            if let refusal = try await changed(profile, since: checked, on: connection) { return .failure(refusal) }
            let started = try await connection.ask("role.resolve", ["role": "primary"], revision: revision)
            let name = RunnerControl.shown(profile)
            if let id = started.wait, !id.isEmpty {
                return .success("Starting Primary, profile " + name + ". Operation " + RunnerControl.shown(id) + " requested.")
            }
            return .success("Primary, profile " + name + ", is serving.")
        } catch Failure.refused(let why) {
            return .failure(RunnerControl.shown(why))
        } catch {
            return .failure("Cannot confirm the start. Refresh the local model list to see what runs.")
        }
    }

    private static func primary(_ status: Reply.Result) -> RunnerLocal.Primary {
        let binding = status.roles?.roles?.primary
        var elsewhere: String?
        if status.local_override?.takesPrimary == true {
            elsewhere = "the local override"
        } else if let endpoint = binding?.endpoint_id {
            let name = status.endpoints?.first { $0.endpoint_id == endpoint }?.name ?? endpoint
            elsewhere = "the attached server " + name
        }
        let profile = elsewhere == nil ? binding?.profile_id : nil
        let local = status.local_override?.state == "active" ? status.local_override?.file : nil
        let matches = status.instances?.filter { instance in
            if let local { return instance.override?.file == local }
            return profile != nil && instance.profile == profile && instance.override == nil
        } ?? []
        let server = matches.first { ["serving", "unloaded", "loading", "starting"].contains($0.state) }
            ?? matches.first { $0.pause != nil }
        var primary = RunnerLocal.Primary(profile: profile, elsewhere: elsewhere, revision: status.roles?.revision, serving: server?.name)
        primary.localFile = local
        if let server { primary.state = server.pause != nil && server.state == "stopped" ? "paused" : server.state }
        return primary
    }

    public func setStatusLineVisible(_ visible: Bool) {
        guard statusVisible != visible else { return }
        statusVisible = visible
        if visible { statusWatchEndedPath = nil }
        syncStatusWatch()
    }

    public func setStatusFocus(_ target: Target?) {
        guard statusFocus != target else { return }
        statusFocus = target
        publishStatusLine()
    }

    public func perform(_ action: RunnerStatusLine.Action) async -> String? {
        guard !statusActionBusy, let client = connection else { return nil }
        statusActionBusy = true
        publishStatusLine(force: true)
        defer {
            statusActionBusy = false
            publishStatusLine(force: true)
        }
        do {
            let params = ["instance_id": action.instanceID]
            _ = try await client.ask(action.kind.rawValue, params)
            return nil
        } catch Failure.refused(let why) {
            return RunnerControl.shown(why)
        } catch {
            if client === connection, client.ended {
                connection = nil
                syncStatusWatch()
            }
            return "Cannot confirm controller status. Refresh before trying again."
        }
    }

    private func publishStatusLine(at now: Date = Date(), force: Bool = false) {
        let busy = Set(registrations.values.compactMap { $0.busy ? $0.target.instance : nil })
        let next = statusSnapshot?.line(focus: statusFocus, at: now, busyInstances: busy)
        let badge = statusSnapshot?.badge
        if force || statusLine != next || statusBadge != badge {
            statusLine = next
            statusBadge = badge
            onStatusLine?(next)
        }
    }

    private func syncStatusWatch() {
        let path = connection?.socketPath
        if path != statusWatchEndedPath { statusWatchEndedPath = nil }
        guard statusVisible, let path, statusWatchEndedPath != path else {
            if statusWatch != nil {
                statusWatch?.cancel()
                statusWatch = nil
                statusWatchPath = nil
            }
            if statusSnapshot != nil {
                statusSnapshot = nil
                publishStatusLine()
            }
            return
        }
        if statusWatch != nil, statusWatchPath == path { return }
        statusWatch?.cancel()
        statusWatchPath = path
        guard let stream = connection?.watch(RunnerStatusState.self) else { return }
        statusWatch = Task { [weak self] in
            do {
                for try await snapshot in stream {
                    guard !Task.isCancelled, let self else { return }
                    self.statusSnapshot = snapshot
                    self.publishStatusLine()
                    try await Task.sleep(nanoseconds: 250_000_000)
                }
            } catch {}
            guard !Task.isCancelled, let self, self.statusWatchPath == path else { return }
            self.statusWatch = nil
            self.statusWatchPath = nil
            self.statusWatchEndedPath = path
            self.statusSnapshot = nil
            self.publishStatusLine()
        }
    }

    public func quit() {
        statusWatch?.cancel()
        statusWatch = nil
        statusWatchPath = nil
        statusWatchEndedPath = nil
        statusSnapshot = nil
        publishStatusLine()
        history = nil
        proposed = nil
        usage = [:]
        stopObserving()
        registrations = [:]
        generation += 1
        ensuring?.cancel()
        ensuring = nil
        passive?.quit()
        passive = nil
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

extension RunnerRoles {
    /// The Versions rows for a `version.list` answer, for a test.
    nonisolated static func versionRows(_ answer: Data) throws -> [Group] {
        try JSONDecoder().decode(Reply.Result.self, from: answer).versionRows()
    }
}

private struct Reply: Decodable {
    typealias Problem = RunnerOperation.Problem
    struct Profile: Decodable { let profile_id: String; let revision: UInt64?; let error: String? }
    struct Binding: Decodable { let profile_id, endpoint_id: String? }
    struct Bindings: Decodable { let primary, helper: Binding? }
    struct Defaults: Decodable { let pi, deshi: String? }
    struct Roles: Decodable { let revision: UInt64?; let roles: Bindings?; let harness_roles: Defaults? }
    struct Endpoint: Decodable { let endpoint_id, name: String }
    struct Pause: Decodable { let release: Problem? }
    struct Instance: Decodable {
        let name, state, instance_id, started_by: String
        let profile, origin, started_at: String?
        let bound_panes, busy_panes: [String]?
        let displaced_since: String?
        let warnings: [String]?
        let pid: UInt64?
        let asked: RunnerSettings.Asked?
        let effective: RunnerSettings.Effective?
        let differences: [RunnerSettings.Difference]?
        let artifact: RunnerSettings.Artifact?
        let operation_id: String?
        let pause: Pause?
        let failure: Problem?
        let `override`: RunnerOverride?
        let restart_needed: [String]?
    }
    typealias Operation = RunnerOperation
    struct Installed: Decodable { let version: String; let binary_checks: [String] }
    struct Offer: Decodable { let version: String; let size_bytes: UInt64 }
    struct Cached: Decodable {
        let path, repo: String?
        let size_bytes: UInt64?
        let complete, auxiliary: Bool?
        let used_by: [String]?
    }
    struct CacheProblem: Decodable { let error: String? }
    struct Fit: Decodable { let refusal: Problem? }
    struct Result: Decodable, Sendable {
        let local_override: RunnerOverride?
        let turns: [RunnerHistory.Turn]?
        let events: [RunnerHistory.Event]?
        let estimated_bars: [RunnerReadings.Estimate]?
        struct OptionProblem: Decodable, Sendable { let field, reason: String }
        let fields: [RunnerProfileForm.Availability]?
        let problems: [OptionProblem]?
        let fit_answer: String?
        var document: Data?
        /// The whole result of `model.choices` and `fit.preview`, which `RunnerLocal` reads.
        var raw: Data?
        let profile_id: String?
        let models: [Cached]?
        let errors: [CacheProblem]?
        let answer, checked_at, runner_version, kv_format: String?
        let gpu_layers, layers, context: Int?
        let missing: [Problem]?
        let fit: Fit?
        let previous_model: String?
        let previous_context: UInt32?
        let imported: Bool?

        func previousRows() -> [RunnerRoles.Group] {
            guard let previous_model, let imported else { return [] }
            var input = ["model": previous_model]
            if let previous_context { input["context"] = String(previous_context) }
            let model = RunnerControl.shown(previous_model) + " · context " + (input["context"] ?? "auto")
            if imported { return [.init("Restored previous selection as Primary · " + model)] }
            return [.init("Previous selection needs a complete, unique cached model · " + model,
                          [.init("Review model", "hubForm", input)])]
        }

        let question: RunnerDownload.Selection?
        let download_bytes, free_disk_bytes, header_bytes, available_ram_bytes: UInt64?
        let disk_short: Bool?

        func downloadRows(for model: String) -> [RunnerRoles.Group] {
            func amount(_ bytes: UInt64?) -> String {
                guard let bytes else { return "unknown" }
                return ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .binary)
            }
            var rows = [RunnerRoles.Group("Headers " + amount(header_bytes) + " · to download " + amount(download_bytes)
                                          + " · free disk " + amount(free_disk_bytes))]
            if let available_ram_bytes { rows.append(.init("Available memory " + amount(available_ram_bytes))) }
            if disk_short == true { rows.append(.init("Not enough free space in the Runner cache.")) }
            guard let request = question?.accepted(for: model) else {
                rows.append(.init("No revision and file selection available. Check the model again."))
                return rows
            }
            return rows + request.rows(answer: answer ?? "", diskShort: disk_short)
        }

        let versions: [Installed]?
        let offers: [Offer]?
        /// The Runner that Dojo's earlier Runner pane kept, where a start would take it.
        struct Earlier: Decodable { let path: String; let version: String?; let usable: Bool }
        let earlier: Earlier?
        let version, selected, next_start: String?
        let installed, built_in_digest: Bool?
        let size_bytes: UInt64?

        private func offer(_ v: String, bytes: UInt64?, pinned: Bool, installed: Bool) -> RunnerRoles.Group {
            let name = RunnerControl.shown(v)
            let size = bytes.map { String(format: "%.1f MiB", Double($0) / 1_048_576) } ?? "size unknown"
            let checks = pinned ? "release checksum and built-in digest" : "release checksum only, no built-in digest"
            return RunnerRoles.Group("Runner " + name + " · " + size + " · " + checks,
                installed ? [] : [.init("Install " + name, "version.install", ["version": v])])
        }

        func versionRows() throws -> [RunnerRoles.Group] {
            if let version, let installed {
                return [offer(version, bytes: size_bytes, pinned: built_in_digest == true, installed: installed),
                        .init(installed ? "Already installed." : "Latest release. Installing leaves running servers unchanged.")]
            }
            guard let versions else { throw Failure.invalid }
            let show = RunnerControl.shown
            var rows = [RunnerRoles.Group("Selected " + show(selected ?? "newest") + " for future starts.",
                [.init("Use newest", "version.select", ["version": "newest"]),
                 .init("Use PATH", "version.select", ["version": "path"])])]
            if let next_start {
                rows.append(.init("Next start · " + show(next_start)))
            } else if let earlier, earlier.usable, let v = earlier.version {
                // The controller copies the earlier Runner in first: the one answer the CLI gives too.
                rows.append(.init("Next start · the earlier Runner " + show(v) + " at " + show(earlier.path)
                                  + ", copied into the versions first, by its built-in digest"))
            }
            if let error { rows.append(.init(show(error.message))) }
            for item in versions {
                let v = show(item.version)
                let sums = item.binary_checks.contains("release_sums"), pinned = item.binary_checks.contains("built_in_digest")
                let checks = sums ? (pinned ? "release checksum and built-in digest" : "release checksum only")
                    : pinned ? "built-in digest only" : "no verification record"
                rows.append(.init("Installed " + v + " · " + checks,
                    [.init("Use " + v, "version.select", ["version": item.version])]))
            }
            for item in offers ?? [] where !versions.contains(where: { $0.version == item.version }) {
                rows.append(offer(item.version, bytes: item.size_bytes, pinned: true, installed: false))
            }
            rows.append(.init("Check GitHub for a newer release. Results are cached for a day.",
                              [.init("Check latest", "version.check")]))
            return rows
        }

        func inventory() throws -> [RunnerRoles.Group] {
            guard let models else { throw Failure.invalid }
            var rows = [RunnerRoles.Group("Runner cache · sizes only")]
            for model in models {
                let file = model.path.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "Unknown file"
                let size = model.size_bytes.map { String(format: "%.2f GiB", Double($0) / 1_073_741_824) } ?? "size unknown"
                let state = model.complete == true ? "complete" : "incomplete"
                var parts = [file, model.repo, size, state].compactMap { $0 }
                if let names = model.used_by, !names.isEmpty { parts.append("used by " + names.joined(separator: ", ")) }
                var choices: [RunnerRoles.Control] = []
                if model.auxiliary == true { parts.append("auxiliary") }
                if let path = model.path, path.hasPrefix("/"), model.complete == true, model.auxiliary == false,
                   path.rangeOfCharacter(from: .controlCharacters) == nil {
                    choices.append(.init("Create profile from GGUF", "newProfile", ["path": path]))
                }
                rows.append(.init(RunnerControl.shown(parts.joined(separator: " · ")), choices))
            }
            for error in errors ?? [] { rows.append(.init(RunnerControl.shown(error.error ?? "Could not read a cache entry."))) }
            if rows.count == 1 { rows.append(.init("No cached models found.")) }
            return rows
        }

        func fitReport(_ name: String) throws -> [RunnerRoles.Group] {
            guard let answer else { throw Failure.invalid }
            let verdict = RunnerLocal.verdict(answer)
            var parts = [name, verdict]
            if let context { parts.append("\(context) tokens") }
            if let kv_format { parts.append("KV " + kv_format) }
            if let gpu_layers, let layers { parts.append("\(gpu_layers) of \(layers) layers on GPU") }
            if let runner_version { parts.append("Runner " + runner_version) }
            if let checked_at { parts.append(checked_at) }
            var lines = [parts.joined(separator: " · ")]
            if let kv_format, let asked = question?.kv, asked != "auto", asked != kv_format {
                lines.append("Runner estimated memory for KV \(kv_format). You requested \(asked).")
            }
            if let warning = RunnerRoles.Target.piWarning(context) {
                lines.append(warning + ". Check the context and Pi’s compaction settings.")
            }
            if let reason = fit?.refusal?.message { lines.append(reason) }
            for issue in missing ?? [] {
                if let part = issue.part, part > 0, let files = question?.files, part <= files.count {
                    lines.append("Part \(part) · " + files[part - 1] + " · " + issue.message)
                } else {
                    lines.append(issue.message)
                }
            }
            let bars = answer == "incomplete" ? [] : (estimated_bars ?? []).map { $0.row(at: Date()) }
            return lines.map { RunnerRoles.Group(RunnerControl.shown($0)) } + bars
        }

        let profiles: [Profile]?
        let roles: Roles?
        let endpoints: [Endpoint]?
        let instances: [Instance]?
        let operations: [Operation]?
        let operation_id: String?
        // An operation's target is an id, while a resolved role's target holds the model.
        struct Target: Decodable {
            var model, tool_protocol, started_at: String?
            var context: Int?
            var load_generation: UInt64?
            private enum Key: CodingKey { case model, context, tool_protocol, load_generation, started_at }
            init(from decoder: Decoder) throws {
                if (try? decoder.singleValueContainer().decode(String.self)) != nil { return }
                let keys = try decoder.container(keyedBy: Key.self)
                model = try keys.decodeIfPresent(String.self, forKey: .model)
                context = try keys.decodeIfPresent(Int.self, forKey: .context)
                load_generation = try keys.decodeIfPresent(UInt64.self, forKey: .load_generation)
                started_at = try keys.decodeIfPresent(String.self, forKey: .started_at)
                tool_protocol = try keys.decodeIfPresent(String.self, forKey: .tool_protocol)
            }
        }
        let socket, url, effective_role, wait, phase, instance_id, endpoint_id: String?
        let target: Target?
        let error: Problem?
    }
    let schema, id: String?
    let ok: Bool
    let result: Result?
    let error: Problem?

    func checked() throws -> Result {
        guard schema == RunnerControl.schema else { throw Failure.invalid }
        // A role that is not set gets the steps that set it up, wherever it was asked for.
        if !ok, let message = error?.message { throw Failure.refused(error?.code == "role_not_set" ? RunnerRoles.setupSteps : message) }
        guard ok, let result else { throw Failure.invalid }
        return result
    }
}

/// Runner's Unix sockets are nonblocking. A request can be larger than the socket buffer.
enum RunnerSocket {
    static func retry(_ error: Int32) -> Bool {
        error == EINTR || error == EAGAIN || error == EWOULDBLOCK
    }

    static func wait(_ fd: Int32, for event: Int32, until: UInt64, cancelled: DispatchSemaphore? = nil) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < until else { throw Failure.invalid }
            if cancelled?.wait(timeout: .now()) == .success { throw CancellationError() }
            let left = Int32((until - now + 999_999) / 1_000_000)
            var p = pollfd(fd: fd, events: Int16(event), revents: 0)
            let n = poll(&p, 1, cancelled == nil ? left : min(250, left))
            if n == 0 || (n < 0 && errno == EINTR) { continue }
            guard n > 0, p.revents & Int16(event) != 0 else { throw Failure.invalid }
            return
        }
    }

    static func sendAll(_ line: Data, to fd: Int32, until: UInt64, cancelled: DispatchSemaphore? = nil) throws {
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        try line.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                try wait(fd, for: POLLOUT, until: until, cancelled: cancelled)
                let n = send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, flags)
                if n < 0 && retry(errno) { continue }
                guard n > 0 else { throw Failure.invalid }
                offset += n
            }
        }
    }

    /// Requests share one connection, one at a time, so a long deadline holds every pane's next request.
    /// Only what the controller works on at length gets one: what it answers on a thread of its own
    /// (`can_take_long` in dojo-runner's server.rs), the fits, and the profile options, which run Runner.
    /// A start, a role resolve and an operation read return at once with an operation to follow; this
    /// connection reads operations without `wait`.
    static func timeout(_ name: String) -> UInt64 {
        // A custom cache can require two version checks and two inventories.
        if name == "model.choices" { return 100 }
        if name.hasPrefix("version.") ||
            ["instance.resume", "endpoint.add", "telemetry.get", "supervisor.shutdown", "profile.import", "profile.options",
             "inventory.list", "fit.check", "fit.preview"].contains(name) { return 65 }
        return 3
    }
}

/// One serial owner for the window's nonblocking socket. Only the frame writer and
/// decoder run here. A slow fit or download never waits on the reader's queue.
private final class RunnerConnection: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dojo.runner.window")
    private let path: String
    fileprivate var socketPath: String { path }
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var buffer = Data()
    /// Read by the desktop and by the socket queue without waiting for any socket I/O.
    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var raised: Bool { lock.withLock { value } }
        func raise() { lock.withLock { value = true } }
    }
    private let closed = Flag()
    var ended: Bool { closed.raised }
    private var registered = false
    private var joining = false
    private var roster: [String: RunnerRoles.Binding]
    private typealias Answer = Result<Reply.Result, Error>
    private var pending: [String: (Answer) -> Void] = [:]
    private var names: [String: String] = [:]
    private var waiting: [String: () -> Void] = [:]
    private var subscription: String?
    private var snapshots = RunnerWatchStore()

    init(path: String, initial: [RunnerRoles.Binding] = []) {
        self.path = path
        roster = Dictionary(uniqueKeysWithValues: initial.map { ($0.id, $0) })
    }

    deinit { reader?.cancel() }

    func catalogue(useEarlier: Bool) async throws -> (Reply.Result, Data) {
        let status = try await ask("status", [:], desktop: false)
        if useEarlier { _ = try await ask("inventory.list", [:], desktop: false) }
        guard let raw = try await ask("model.choices", [:], desktop: false).raw else { throw Failure.invalid }
        return (status, raw)
    }

    func checkHeaders(_ payload: Data) async throws -> Reply.Result {
        try await ask("fit.check", [:], payload: payload, desktop: false)
    }

    func ask(_ name: String, _ params: [String: String], revision: UInt64? = nil, payload: Data? = nil,
             desktop: Bool = true) async throws -> Reply.Result {
        let id = UUID().uuidString
        let cancellable = ["fit.check", "fit.preview", "profile.options"].contains(name)
        let cancelled = Flag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let alreadyCancelled = Task.isCancelled
                queue.async {
                    guard !alreadyCancelled, !cancelled.raised else { continuation.resume(throwing: CancellationError()); return }
                    var body: [String: Any] = params
                    if let payload {
                        guard let dict = (try? JSONSerialization.jsonObject(with: payload)) as? [String: Any] else {
                            continuation.resume(throwing: Failure.invalid)
                            return
                        }
                        body = dict
                    }
                    if let revision { body["base_revision"] = revision }
                    self.enqueue(id, name, body, desktop: desktop, timeout: name == "fit.check" && payload != nil ? 600 : RunnerSocket.timeout(name)) {
                        continuation.resume(with: $0)
                    }
                }
            }
        } onCancel: {
            if cancellable {
                cancelled.raise()
                self.queue.async { self.cancel(id, error: CancellationError()) }
            }
        }
    }

    private func enqueue(_ id: String, _ name: String, _ body: [String: Any], desktop: Bool = false,
                         timeout: UInt64 = 3, reply: @escaping (Answer) -> Void) {
        guard !ended else { reply(.failure(Failure.invalid)); return }
        pending[id] = reply
        names[id] = name
        queue.asyncAfter(deadline: .now() + .seconds(Int(timeout))) { [weak self] in
            self?.cancel(id, error: Failure.invalid)
        }
        let start = { [weak self] in
            guard let self, self.pending[id] != nil else { return }
            do { try self.write(name, body, id: id) }
            catch { self.end() }
        }
        if !desktop || registered { start(); return }
        waiting[id] = start
        guard !joining else { return }
        joining = true
        enqueue(UUID().uuidString, "desktop.hello", [:]) { [weak self] answer in
            guard let self else { return }
            guard case .success = answer else { self.end(); return }
            self.registered = true
            self.joining = false
            self.register(Array(self.roster.values))
            let requests = self.waiting
            self.waiting.removeAll()
            for send in requests.values { send() }
        }
    }

    private func cancel(_ id: String, error: Error) {
        guard let reply = pending.removeValue(forKey: id) else { return }
        let name = names.removeValue(forKey: id) ?? ""
        if waiting.removeValue(forKey: id) == nil, ["fit.check", "fit.preview", "profile.options"].contains(name) {
            do { try write("stream.end", ["stream": id]) } catch { end() }
        }
        reply(.failure(error))
    }

    private struct Frame: Decodable {
        let schema, id: String
        let event: String?
    }

    private func readReady() {
        var bytes = [UInt8](repeating: 0, count: 16384)
        do {
            // Yield between batches to admit cancellation and pane activity during a telemetry burst.
            for _ in 0..<8 {
                guard fd >= 0 else { return }
                let count = recv(fd, &bytes, bytes.count, 0)
                if count < 0 && RunnerSocket.retry(errno) { return }
                guard count > 0 else { throw Failure.invalid }
                buffer.append(contentsOf: bytes.prefix(count))
                while let newline = buffer.firstIndex(of: 10) {
                    guard newline - buffer.startIndex <= RunnerControl.answerMax else { throw Failure.invalid }
                    let data = Data(buffer[..<newline])
                    buffer.removeSubrange(...newline)
                    let frame = try JSONDecoder().decode(Frame.self, from: data)
                    guard frame.schema == RunnerControl.schema else { throw Failure.invalid }
                    if frame.id == subscription {
                        do { try snapshots.receive(data, event: frame.event) }
                        catch { stopWatch(error) }
                    } else if let reply = pending.removeValue(forKey: frame.id) {
                        let name = names.removeValue(forKey: frame.id) ?? ""
                        reply(Result { try self.decode(data, name: name) })
                    }
                    // A late answer may follow stream.end. IDs are never reused.
                }
                guard buffer.count <= RunnerControl.answerMax else { throw Failure.invalid }
            }
        } catch { end() }
    }

    func watch<M: RunnerWatch>(_ type: M.Type) -> AsyncThrowingStream<M.Snapshot, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let key = UUID()
            queue.async {
                guard !self.ended else { output.finish(throwing: Failure.invalid); return }
                let previous = self.snapshots.topics
                self.snapshots.add(type, key: key, output: output)
                self.resubscribe(previous)
            }
            output.onTermination = { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self else { return }
                    let previous = self.snapshots.topics
                    self.snapshots.remove(key)
                    self.resubscribe(previous)
                }
            }
        }
    }

    private func resubscribe(_ previous: [String]) {
        let topics = snapshots.topics
        guard topics != previous else { return }
        do {
            if let old = subscription { try write("stream.end", ["stream": old]); subscription = nil }
            guard !topics.isEmpty else { return }
            let id = UUID().uuidString
            subscription = id
            snapshots.reset(id)
            try write("watch", ["topics": topics], id: id)
            queue.asyncAfter(deadline: .now() + .seconds(10)) { [weak self] in
                guard let self, self.subscription == id, !self.snapshots.ready else { return }
                self.stopWatch(Failure.invalid)
            }
        } catch { end() }
    }

    private func stopWatch(_ error: Error) {
        if let id = subscription, fd >= 0 { try? write("stream.end", ["stream": id]) }
        subscription = nil
        snapshots.finish(error)
    }

    private let capacity = DispatchSemaphore(value: 64)

    func report(_ data: Data, pane: String) {
        guard capacity.wait(timeout: .now()) == .success else { return }
        queue.async {
            guard self.registered, var fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                self.capacity.signal()
                return
            }
            fields["pane_id"] = pane
            self.enqueue(UUID().uuidString, "turn.report", fields) { [capacity = self.capacity] _ in capacity.signal() }
        }
    }

    private func hold(_ op: String, _ fields: [String: Any]) {
        enqueue(UUID().uuidString, op, fields) { [weak self] answer in
            if case .failure(let error) = answer {
                if case Failure.refused = error, op == "pane.use" { return }
                self?.end()
            }
        }
    }

    private func register(_ changes: [RunnerRoles.Binding]) {
        for item in changes {
            var fields: [String: Any] = ["pane_id": item.id, "pane_name": item.name, "harness": item.kind.rawValue,
                                          "role": item.target.role, "busy": item.busy]
            fields["instance_id"] = item.target.instance
            fields["endpoint_id"] = item.target.endpoint
            hold("pane.use", fields)
        }
    }

    func activity(_ changes: [RunnerRoles.Binding], released: [String]) {
        queue.async {
            for item in changes { self.roster[item.id] = item }
            for id in released { self.roster[id] = nil }
            guard self.registered else { return }
            self.register(changes)
            for id in released { self.hold("pane.release", ["pane_id": id]) }
        }
    }

    private func end() {
        guard !ended else { return }
        closed.raise()
        if let reader { reader.cancel(); self.reader = nil } else if fd >= 0 { close(fd) }
        fd = -1
        registered = false
        stopWatch(Failure.invalid)
        let replies = pending
        pending.removeAll()
        waiting.removeAll()
        for reply in replies.values { reply(.failure(Failure.invalid)) }
    }

    func quit() {
        let sent = DispatchSemaphore(value: 0)
        queue.async {
            if self.registered { try? self.write("desktop.quit", [:]) }
            self.end()
            sent.signal()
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
        if result != 0 {
            guard errno == EINPROGRESS || errno == EINTR || errno == EALREADY else { throw Failure.invalid }
            try RunnerSocket.wait(fd, for: POLLOUT, until: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else { throw Failure.invalid }
        }
        let socket = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        reader = source
        source.setEventHandler { [weak self] in self?.readReady() }
        source.setCancelHandler { close(socket) }
        source.resume()
    }

    private func write(_ name: String, _ params: [String: Any], id: String = UUID().uuidString) throws {
        guard !ended else { throw Failure.invalid }
        if fd < 0 { try open() }
        var line = try JSONSerialization.data(withJSONObject: [
            "schema": RunnerControl.schema, "id": id, "op": name, "params": params
        ])
        line.append(10)
        try RunnerSocket.sendAll(line, to: fd, until: DispatchTime.now().uptimeNanoseconds + 3_000_000_000)
    }

    private func decode(_ line: Data, name: String) throws -> Reply.Result {
        let reply = try JSONDecoder().decode(Reply.self, from: line)
        if reply.schema == RunnerControl.schema, !reply.ok,
           name == "profile.options" || name == "profile.save",
           let problem = reply.error, let field = problem.details?.field {
            throw RunnerProfileForm.Invalid(message: RunnerControl.shown(problem.message), field: field)
        }
        var result = try reply.checked()
        // Preserve fields the form does not edit, including version constraints.
        if name == "profile.get", let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
           let profile = object["result"] as? [String: Any] {
            result.document = try JSONSerialization.data(withJSONObject: profile)
        }
        if ["model.choices", "fit.preview", "fit.check"].contains(name), let object = try JSONSerialization.jsonObject(with: line) as? [String: Any],
           var answer = object["result"] as? [String: Any] {
            // The pinned repository revision belongs to Selection. Preview
            // uses this same key for the numeric local profile revision.
            if name == "fit.check", var question = answer["question"] as? [String: Any] {
                question.removeValue(forKey: "revision")
                answer["question"] = question
            }
            result.raw = try JSONSerialization.data(withJSONObject: answer)
        }
        return result
    }
}
