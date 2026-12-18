#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation

/// One local Runner status row at the bottom of the window.
public struct RunnerStatusLine: Equatable, Sendable {
    public enum Tone: Int, Equatable, Sendable {
        case ready, active, warning, muted
    }

    public struct Part: Equatable, Sendable {
        public let text: String
        public let detail: String
        public let stale: Bool

        public init(text: String, detail: String, stale: Bool = false) {
            self.text = text
            self.detail = detail
            self.stale = stale
        }
    }

    public struct Memory: Equatable, Sendable {
        public let label: String
        public let meter: RunnerMeter?
        public let figure: String
        public let detail: String
        public let stale: Bool

        public init(label: String, meter: RunnerMeter?, figure: String, detail: String, stale: Bool = false) {
            self.label = label
            self.meter = meter
            self.figure = figure
            self.detail = detail
            self.stale = stale
        }
    }

    public struct Sample: Equatable, Sendable {
        public let tokPerSecond: Double?
        public let normalized: Double?
        public let newLoad: Bool

        public init(tokPerSecond: Double?, normalized: Double?, newLoad: Bool) {
            self.tokPerSecond = tokPerSecond
            self.normalized = normalized
            self.newLoad = newLoad
        }
    }

    public struct Decode: Equatable, Sendable {
        public let rate: String
        public let samples: [Sample]
        public let detail: String
        public let stale: Bool

        public var hasSparkline: Bool { samples.contains { $0.normalized != nil } }

        public init(rate: String, samples: [Sample], detail: String, stale: Bool = false) {
            self.rate = rate
            self.samples = samples
            self.detail = detail
            self.stale = stale
        }
    }

    public struct Action: Equatable, Sendable {
        public enum Kind: String, Equatable, Sendable {
            case yieldGPU = "instance.pause"
            case resume = "instance.resume"
        }

        public let kind: Kind
        public let title: String
        public let instanceID: String
        public let detail: String

        public init(kind: Kind, title: String, instanceID: String, detail: String) {
            self.kind = kind
            self.title = title
            self.instanceID = instanceID
            self.detail = detail
        }
    }

    public struct Layout: Equatable, Sendable {
        public let showsMemory: Bool
        public let showsDecodeText: Bool
        public let showsSparkline: Bool
        public let showsReuse: Bool
        public let showsSlots: Bool

        public init(showsMemory: Bool, showsDecodeText: Bool, showsSparkline: Bool, showsReuse: Bool, showsSlots: Bool) {
            self.showsMemory = showsMemory
            self.showsDecodeText = showsDecodeText
            self.showsSparkline = showsSparkline
            self.showsReuse = showsReuse
            self.showsSlots = showsSlots
        }
    }

    public let instanceID: String?
    public let endpointID: String?
    public let scope: String
    public let condition: String
    public let conditionCode: String
    public let tone: Tone
    public let conditionDetail: String
    public let memory: Memory
    public let decode: Decode
    public let reuse: Part
    public let slots: Part
    public let action: Action?
    public let summary: String

    /// Returns the focused pane's local Runner target when a live local Runner pane is in focus;
    /// nil means fall back to the Primary role (non-Runner pane, SSH pane, or Bocka/Runner tab).
    public static func focusTarget<Pane: Equatable>(
        shown: Shown<Pane>,
        focusedPane: Pane?,
        panes: [(id: Pane, live: Bool, target: RunnerRoles.Target?)]
    ) -> RunnerRoles.Target? {
        let candidate: Pane?
        switch shown {
        case .bocka, .runner:
            return nil
        case .pane(let id):
            candidate = id
        case .all:
            candidate = focusedPane
        }
        guard let candidate, let item = panes.first(where: { $0.id == candidate }), item.live else { return nil }
        return item.target
    }

    /// Progressive right-to-left part drop order:
    /// 6 (slots), 5 (prompt reused), 3 (memory), then the sparkline. Parts 1, 2 and 7 always stay.
    public static func steppedLayout(step: Int, hasSparkline: Bool = true) -> Layout {
        let clamped = max(0, min(5, step))
        return Layout(
            showsMemory: clamped < 3,
            showsDecodeText: clamped < 5,
            showsSparkline: hasSparkline && clamped < 4,
            showsReuse: clamped < 2,
            showsSlots: clamped < 1
        )
    }

    public static func step(forWidth width: Double) -> Int {
        if width >= 1080 { return 0 }
        if width >= 940 { return 1 }
        if width >= 800 { return 2 }
        if width >= 680 { return 3 }
        return 4
    }

    public static func layout(forWidth width: Double, hasSparkline: Bool = true) -> Layout {
        steppedLayout(step: step(forWidth: width), hasSparkline: hasSparkline)
    }
}

/// Incremental state accumulated from one read-only `watch` stream without the `machine` topic.
struct RunnerStatusState: Sendable {
    static let topics = ["role", "instance", "endpoint", "operation", "telemetry", "turn"]
    static let maxTurnsPerTarget = 60

    struct ProblemError: Decodable, Sendable {
        let message: String
    }

    struct RoleTarget: Decodable, Sendable {
        let profile_id: String?
        let endpoint_id: String?
    }

    struct RoleBindings: Decodable, Sendable {
        let primary: RoleTarget?
        let helper: RoleTarget?
    }

    struct Roles: Decodable, Sendable {
        let revision: UInt64?
        let roles: RoleBindings?
    }

    struct Pause: Decodable, Sendable {
        let since: String?
        let method: String?
        let release: ProblemError?
    }

    struct Instance: Decodable, Sendable {
        let instance_id: String
        let name: String
        let origin: String?
        let started_by: String?
        let state: String
        let profile: String?
        let resident_model: String?
        let active_requests: UInt64?
        let operation_id: String?
        let pause: Pause?
        let failure: ProblemError?
    }

    struct Endpoint: Decodable, Sendable {
        let endpoint_id: String
        let name: String
        let reachable: Bool
        let resident_model: String?
    }

    struct Operation: Decodable, Sendable {
        let operation_id: String
        let kind: String?
        let target: String?
        let phase: String
        let waiting_for: [String]?
    }

    struct WatchedServer: Decodable, Sendable {
        struct ConditionMeta: Decodable, Sendable {
            let code: String?
            let since: String?
        }
        struct OpenRequest: Decodable, Sendable {
            let request_id: String
        }
        let server: RunnerReadings.Server
        let condition: ConditionMeta
        let open_requests: [OpenRequest]?

        var key: String? { server.instance_id ?? server.endpoint_id }

        private enum CodingKeys: String, CodingKey {
            case condition, open_requests
        }

        init(from decoder: Decoder) throws {
            server = try RunnerReadings.Server(from: decoder)
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            condition = try keys.decode(ConditionMeta.self, forKey: .condition)
            open_requests = try keys.decodeIfPresent([OpenRequest].self, forKey: .open_requests)
        }
    }

    private struct StoredTurn: Sendable {
        let sequence: UInt64
        let turn: RunnerHistory.Turn

        var targetKey: String? { turn.instance_id ?? turn.endpoint_id }
    }

    private struct Frame: Decodable {
        struct Initial: Decodable {
            struct Supervisor: Decodable { let `protocol`: Int? }
            let supervisor: Supervisor?
            let roles: Roles?
            let instances: [Instance]?
            let endpoints: [Endpoint]?
            let operations: [Operation]?
            let telemetry: [WatchedServer]?
            let turns: [RunnerHistory.Turn]?
        }
        let schema: String
        let id: String
        let event: String?
        let ok: Bool?
        let result: Initial?
    }

    private struct Change<T: Decodable>: Decodable { let data: T }
    private struct Removal: Decodable { let object, id: String }
    enum Problem: Error { case invalid }

    let id: String
    private(set) var initialized = false
    private var roles: Roles?
    private var instances: [Instance] = []
    private var endpoints: [Endpoint] = []
    private var operations: [Operation] = []
    private var telemetry: [WatchedServer] = []
    private var turns: [StoredTurn] = []
    private var nextTurnSequence: UInt64 = 0

    init(id: String) { self.id = id }

    mutating func receive(_ line: Data) throws {
        let decoder = JSONDecoder()
        let frame = try decoder.decode(Frame.self, from: line)
        guard frame.id == id, frame.schema == RunnerControl.schema else { throw Problem.invalid }
        if !initialized {
            guard frame.ok == true, frame.event == nil, let first = frame.result else { throw Problem.invalid }
            guard first.supervisor?.protocol != nil || first.roles != nil || first.instances != nil || first.telemetry != nil else {
                throw Problem.invalid
            }
            roles = first.roles
            instances = first.instances ?? []
            endpoints = first.endpoints ?? []
            operations = first.operations ?? []
            telemetry = (first.telemetry ?? []).filter { ($0.key ?? "").isEmpty == false }
            turns = []
            for item in first.turns ?? [] { try insertTurn(item) }
            initialized = true
            return
        }
        guard frame.ok == nil, let event = frame.event else { throw Problem.invalid }
        switch event {
        case "role":
            roles = try decoder.decode(Change<Roles>.self, from: line).data
        case "instance":
            let next = try decoder.decode(Change<Instance>.self, from: line).data
            guard !next.instance_id.isEmpty else { throw Problem.invalid }
            if let index = instances.firstIndex(where: { $0.instance_id == next.instance_id }) {
                instances[index] = next
            } else {
                instances.append(next)
            }
        case "endpoint":
            let next = try decoder.decode(Change<Endpoint>.self, from: line).data
            guard !next.endpoint_id.isEmpty else { throw Problem.invalid }
            if let index = endpoints.firstIndex(where: { $0.endpoint_id == next.endpoint_id }) {
                endpoints[index] = next
            } else {
                endpoints.append(next)
            }
        case "operation":
            let next = try decoder.decode(Change<Operation>.self, from: line).data
            guard !next.operation_id.isEmpty else { throw Problem.invalid }
            if let index = operations.firstIndex(where: { $0.operation_id == next.operation_id }) {
                operations[index] = next
            } else {
                operations.append(next)
            }
        case "telemetry":
            let next = try decoder.decode(Change<WatchedServer>.self, from: line).data
            guard let key = next.key, !key.isEmpty else { throw Problem.invalid }
            if let index = telemetry.firstIndex(where: { $0.key == key }) {
                telemetry[index] = next
            } else {
                telemetry.append(next)
            }
        case "turn":
            let next = try decoder.decode(Change<RunnerHistory.Turn>.self, from: line).data
            try insertTurn(next)
        case "removed":
            let removed = try decoder.decode(Change<Removal>.self, from: line).data
            switch removed.object {
            case "role":
                roles = nil
            case "instance":
                instances.removeAll { $0.instance_id == removed.id }
                telemetry.removeAll { $0.server.instance_id == removed.id }
                turns.removeAll { $0.turn.instance_id == removed.id }
            case "endpoint":
                endpoints.removeAll { $0.endpoint_id == removed.id }
                telemetry.removeAll { $0.server.endpoint_id == removed.id }
                turns.removeAll { $0.turn.endpoint_id == removed.id }
            case "operation":
                operations.removeAll { $0.operation_id == removed.id }
            case "telemetry":
                telemetry.removeAll { $0.key == removed.id }
            case "turn":
                turns.removeAll { $0.turn.request_id == removed.id }
            default:
                break
            }
        default:
            throw Problem.invalid
        }
    }

    private mutating func insertTurn(_ turn: RunnerHistory.Turn) throws {
        guard (turn.instance_id != nil) != (turn.endpoint_id != nil),
              let targetKey = turn.instance_id ?? turn.endpoint_id,
              !targetKey.isEmpty,
              !turn.request_id.isEmpty else {
            throw Problem.invalid
        }
        if let index = turns.firstIndex(where: { $0.turn.request_id == turn.request_id }) {
            turns[index] = StoredTurn(sequence: turns[index].sequence, turn: turn)
        } else {
            nextTurnSequence &+= 1
            turns.append(StoredTurn(sequence: nextTurnSequence, turn: turn))
        }
        let matching = turns.filter { $0.targetKey == targetKey }
        if matching.count > Self.maxTurnsPerTarget {
            let ordered = matching.sorted { lhs, rhs in
                if lhs.turn.ended_at != rhs.turn.ended_at { return lhs.turn.ended_at < rhs.turn.ended_at }
                return lhs.sequence < rhs.sequence
            }
            let dropIDs = Set(ordered.prefix(matching.count - Self.maxTurnsPerTarget).map { $0.turn.request_id })
            turns.removeAll { $0.targetKey == targetKey && dropIDs.contains($0.turn.request_id) }
        }
    }

    func line(focus: RunnerRoles.Target?, at now: Date, busyInstances: Set<String> = []) -> RunnerStatusLine? {
        guard initialized else { return nil }
        let show = RunnerControl.shown

        let roleTitle: String
        let matchedInstance: Instance?
        let matchedEndpoint: Endpoint?
        let matchedServer: WatchedServer?
        let targetInstanceID: String?
        let targetEndpointID: String?
        let rawModel: String

        if let focus {
            roleTitle = focus.role.lowercased() == "helper" ? "Helper" : "Primary"
            if let iid = focus.instance, !iid.isEmpty {
                matchedInstance = instances.first { $0.instance_id == iid }
                matchedEndpoint = nil
                matchedServer = telemetry.first { $0.server.instance_id == iid }
                targetInstanceID = iid
                targetEndpointID = nil
                rawModel = matchedInstance?.resident_model ?? focus.model
            } else if let eid = focus.endpoint, !eid.isEmpty {
                matchedInstance = nil
                matchedEndpoint = endpoints.first { $0.endpoint_id == eid }
                matchedServer = telemetry.first { $0.server.endpoint_id == eid }
                targetInstanceID = nil
                targetEndpointID = eid
                rawModel = matchedEndpoint?.resident_model ?? focus.model
            } else {
                return nil
            }
        } else {
            guard let primary = roles?.roles?.primary else { return nil }
            roleTitle = "Primary"
            if let eid = primary.endpoint_id, !eid.isEmpty {
                matchedInstance = nil
                matchedEndpoint = endpoints.first { $0.endpoint_id == eid }
                matchedServer = telemetry.first { $0.server.endpoint_id == eid }
                targetInstanceID = nil
                targetEndpointID = eid
                rawModel = matchedEndpoint?.resident_model ?? matchedEndpoint?.name ?? eid
            } else if let pid = primary.profile_id, !pid.isEmpty {
                let best = instances
                    .filter { $0.profile == pid }
                    .min { Self.instanceRank($0) < Self.instanceRank($1) }
                matchedInstance = best
                matchedEndpoint = nil
                targetInstanceID = best?.instance_id
                targetEndpointID = nil
                matchedServer = targetInstanceID.flatMap { id in telemetry.first { $0.server.instance_id == id } }
                rawModel = best?.resident_model ?? best?.profile ?? best?.name ?? pid
            } else {
                return nil
            }
        }

        let modelLabel = show(rawModel.isEmpty ? "Runner" : rawModel)
        let scope = "\(roleTitle) · \(modelLabel)"

        let activeOp = matchedInstance.flatMap { inst in
            operations.first { op in
                !["done", "cancelled", "failed"].contains(op.phase) &&
                    (op.operation_id == inst.operation_id || op.target == inst.instance_id)
            }
        }

        let (conditionCode, rawCondition) = Self.resolveCondition(
            server: matchedServer,
            instance: matchedInstance,
            endpoint: matchedEndpoint,
            activeOp: activeOp
        )
        let condition = show(rawCondition)
        let tone = Self.tone(for: conditionCode)
        var conditionExtra: [String] = ["Condition: \(condition)"]
        if let waits = activeOp?.waiting_for, !waits.isEmpty {
            conditionExtra.append("waiting for " + waits.map(show).joined(separator: ", "))
        }
        if let release = matchedInstance?.pause?.release?.message, conditionCode == "paused" {
            conditionExtra.append(show(release))
        } else if let fail = matchedInstance?.failure?.message, conditionCode == "failed" {
            conditionExtra.append(show(fail))
        }
        let conditionDetail = conditionExtra.joined(separator: " · ")

        let memory = Self.buildMemory(server: matchedServer?.server, at: now)
        let (decode, reuse) = Self.buildTurns(
            turns: turns,
            instanceID: targetInstanceID,
            endpointID: targetEndpointID,
            at: now
        )
        let slots = Self.buildSlots(server: matchedServer?.server, at: now)
        let action = Self.buildAction(
            instance: matchedInstance,
            endpointID: targetEndpointID,
            server: matchedServer,
            activeOp: activeOp,
            conditionCode: conditionCode,
            busyInstances: busyInstances
        )

        var summaryParts = [
            scope,
            condition,
            "Memory \(memory.figure)",
            "Decode \(decode.rate)",
            "Prompt \(reuse.text)",
            "Slots \(slots.text)",
        ]
        if let action { summaryParts.append(action.title) }

        return RunnerStatusLine(
            instanceID: targetInstanceID,
            endpointID: targetEndpointID,
            scope: scope,
            condition: condition,
            conditionCode: conditionCode,
            tone: tone,
            conditionDetail: conditionDetail,
            memory: memory,
            decode: decode,
            reuse: reuse,
            slots: slots,
            action: action,
            summary: summaryParts.joined(separator: ", ")
        )
    }

    private static func instanceRank(_ instance: Instance) -> Int {
        if ["serving", "unloaded", "loading"].contains(instance.state) && instance.pause == nil { return 0 }
        if instance.state == "starting" { return 1 }
        if instance.pause != nil { return 2 }
        return 3
    }

    private static func resolveCondition(
        server: WatchedServer?,
        instance: Instance?,
        endpoint: Endpoint?,
        activeOp: Operation?
    ) -> (String, String) {
        if let server {
            let msg = server.server.condition.message
            let code = server.condition.code ?? inferCode(from: msg)
            return (code, msg)
        }
        if let instance {
            if ["draining", "stopping"].contains(instance.state) || ["draining", "waiting"].contains(activeOp?.phase ?? "") {
                return ("draining", "Draining")
            }
            if instance.pause != nil && instance.state == "stopped" {
                return ("paused", "Paused")
            }
            switch instance.state {
            case "serving": return ("idle", "Ready")
            case "unloaded": return ("unloaded", "Unloaded")
            case "starting", "loading": return ("loading", "Loading")
            case "failed": return ("failed", "Failed")
            case "stopped": return ("stopped", "Stopped")
            default: return (instance.state, instance.state.capitalized)
            }
        }
        if let endpoint {
            return endpoint.reachable ? ("idle", "Ready") : ("not_answering", "Runner does not answer")
        }
        return ("stopped", "Not running")
    }

    private static func inferCode(from message: String) -> String {
        let lower = message.lowercased()
        if lower == "ready" { return "idle" }
        if lower == "working" { return "working" }
        if lower == "paused" { return "paused" }
        if lower == "unloaded" { return "unloaded" }
        if lower == "loading" { return "loading" }
        if lower == "draining" { return "draining" }
        if lower == "failed" { return "failed" }
        if lower.contains("does not answer") { return "not_answering" }
        if lower.contains("memory is low") || lower.contains("gpu memory is full") { return "memory_low" }
        if lower.contains("waits for a slot") || lower.contains("wait for a slot") { return "waiting_for_slot" }
        if lower.contains("reading the prompt") { return "rebuilding_prefix" }
        if lower.contains("slower than usual") { return "slow_decode" }
        return "idle"
    }

    private static func tone(for code: String) -> RunnerStatusLine.Tone {
        switch code {
        case "idle":
            return .ready
        case "working", "loading", "rebuilding_prefix", "draining":
            return .active
        case "not_answering", "memory_low", "waiting_for_slot", "slow_decode", "failed":
            return .warning
        default:
            return .muted
        }
    }

    private static func staleSuffix(at source: String?, now: Date) -> String {
        guard let source, !source.isEmpty else { return " (stale)" }
        let parser = ISO8601DateFormatter()
        var date = parser.date(from: source)
        if date == nil {
            parser.formatOptions.insert(.withFractionalSeconds)
            date = parser.date(from: source)
        }
        guard let date else { return " (stale)" }
        return " (stale, \(max(0, Int(now.timeIntervalSince(date)))) s ago)"
    }

    private static func buildMemory(server: RunnerReadings.Server?, at now: Date) -> RunnerStatusLine.Memory {
        let bars = server?.memory?.bars ?? []
        guard let bar = bars.first(where: { $0.mode == "live" && $0.memory == "vram" })
                ?? bars.first(where: { $0.mode == "live" }) else {
            return .init(label: "", meter: nil, figure: "Not available", detail: "Memory: Not available", stale: false)
        }
        let validStates = ["measured", "estimated", "stale"]
        guard bar.total.unit == "bytes", bar.free.unit == "bytes",
              validStates.contains(bar.total.state), validStates.contains(bar.free.state),
              let totalVal = bar.total.value, totalVal > 0, totalVal.isFinite,
              let freeVal = bar.free.value, freeVal >= 0, freeVal.isFinite else {
            let reason = bar.total.text(at: now)
            return .init(label: "", meter: nil, figure: "Not available", detail: "Memory: \(reason)", stale: false)
        }
        let isStale = [bar.total.state, bar.this_runner.state, bar.other.state, bar.free.state].contains("stale")
        let isEstimated = !isStale && [bar.total.state, bar.free.state].contains("estimated")
        let meter: RunnerMeter?
        if isStale {
            meter = nil
        } else if let full = bar.meter {
            meter = full
        } else {
            let unified = bar.memory == "unified"
            if bar.this_runner.state == "unavailable",
               let rest = bar.other.bytes(allowEstimate: unified),
               let avail = bar.free.bytes(allowEstimate: unified),
               rest + avail == totalVal {
                meter = RunnerMeter(runner: 0, other: rest / totalVal)
            } else {
                meter = nil
            }
        }

        let usedVal = max(0, totalVal - min(totalVal, freeVal))
        let usedFormatted = RunnerReadings.Measure.size(usedVal)
        let totalFormatted = RunnerReadings.Measure.size(totalVal)
        let usedParts = usedFormatted.split(separator: " ", maxSplits: 1)
        let totalParts = totalFormatted.split(separator: " ", maxSplits: 1)
        let baseFigure: String
        if usedParts.count == 2, totalParts.count == 2, usedParts[1] == totalParts[1] {
            baseFigure = "\(usedParts[0]) of \(totalFormatted)"
        } else {
            baseFigure = "\(usedFormatted) of \(totalFormatted)"
        }
        let suffix: String
        if isStale {
            suffix = staleSuffix(at: bar.total.at ?? bar.free.at ?? bar.this_runner.at, now: now)
        } else if isEstimated {
            suffix = " (estimated)"
        } else {
            suffix = ""
        }
        let detail = "Live " + bar.row(at: now).title
        return .init(label: "Live", meter: meter, figure: baseFigure + suffix, detail: detail, stale: isStale)
    }

    private static func buildTurns(
        turns: [StoredTurn],
        instanceID: String?,
        endpointID: String?,
        at now: Date
    ) -> (RunnerStatusLine.Decode, RunnerStatusLine.Part) {
        let matching = turns.filter { entry in
            (instanceID != nil && entry.turn.instance_id == instanceID) ||
                (endpointID != nil && entry.turn.endpoint_id == endpointID)
        }
        let ordered = matching.sorted { lhs, rhs in
            if lhs.turn.ended_at != rhs.turn.ended_at { return lhs.turn.ended_at < rhs.turn.ended_at }
            return lhs.sequence < rhs.sequence
        }
        let window = Array(ordered.suffix(maxTurnsPerTarget))
        guard let latest = window.last?.turn else {
            return (
                .init(rate: "Not available", samples: [], detail: "Last turn decode: Not available (no completed turns)", stale: false),
                .init(text: "Not available", detail: "Last turn prompt reused: Not available (no completed turns)", stale: false)
            )
        }

        let rawRates: [Double?] = window.map { entry in
            let tokS = entry.turn.decode.tok_s
            guard tokS.state == "measured", tokS.unit == "tok_s",
                  let val = tokS.value, val > 0, val.isFinite else { return nil }
            return val
        }
        let peak = rawRates.compactMap { $0 }.max()
        let samples: [RunnerStatusLine.Sample] = window.enumerated().map { index, entry in
            let rate = rawRates[index]
            let norm: Double?
            if let rate, let peak, peak > 0 {
                norm = min(1, max(0, rate / peak))
            } else {
                norm = nil
            }
            let newLoad = index > 0 && entry.turn.load_generation != window[index - 1].turn.load_generation
            return .init(tokPerSecond: rate, normalized: norm, newLoad: newLoad)
        }

        let fullDecode = latest.decode.tok_s.text(at: now)
        let decodeStale = latest.decode.tok_s.state == "stale"
        let rateText = fullDecode.hasPrefix("Not available") ? "Not available" : fullDecode
        let measuredCount = rawRates.compactMap { $0 }.count
        let loadSplits = samples.filter(\.newLoad).count
        var decodeDetail = "Last turn decode: \(fullDecode)"
        if measuredCount > 0 {
            decodeDetail += " · trend over \(measuredCount) \(measuredCount == 1 ? "turn" : "turns")"
            if loadSplits > 0 {
                decodeDetail += " across \(loadSplits + 1) model loads"
            }
        }
        let decode = RunnerStatusLine.Decode(rate: rateText, samples: samples, detail: decodeDetail, stale: decodeStale)

        let fullReuse = latest.prompt.reused_share.text(at: now)
        let reuseStale = latest.prompt.reused_share.state == "stale"
        let reuseText = fullReuse.hasPrefix("Not available") ? "Not available" : "\(fullReuse) reused"
        var reuseDetail = "Last turn prompt reused: \(fullReuse.hasPrefix("Not available") ? fullReuse : reuseText)"
        if let reason = latest.prompt.reason_message, !reason.isEmpty {
            reuseDetail += " · " + RunnerControl.shown(reason)
        }
        let reuse = RunnerStatusLine.Part(text: reuseText, detail: reuseDetail, stale: reuseStale)
        return (decode, reuse)
    }

    private static func buildSlots(server: RunnerReadings.Server?, at now: Date) -> RunnerStatusLine.Part {
        guard let slots = server?.slots else {
            return .init(text: "Not available", detail: "Slots: Not available", stale: false)
        }
        let valid = ["measured", "estimated", "stale"]
        guard valid.contains(slots.busy.state), valid.contains(slots.total.state),
              slots.busy.value != nil, slots.total.value != nil else {
            return .init(text: "Not available", detail: "Slots: \(slots.total.text(at: now))", stale: false)
        }
        let stale = slots.busy.state == "stale" || slots.total.state == "stale"
        let text = "\(slots.busy.text(at: now)) of \(slots.total.text(at: now)) busy"
        return .init(text: text, detail: "Slots: \(text)", stale: stale)
    }

    private static func buildAction(
        instance: Instance?,
        endpointID: String?,
        server: WatchedServer?,
        activeOp: Operation?,
        conditionCode: String,
        busyInstances: Set<String>
    ) -> RunnerStatusLine.Action? {
        guard endpointID == nil,
              let instance,
              instance.origin == nil || instance.origin == "managed",
              activeOp == nil else {
            return nil
        }
        let shownName = RunnerControl.shown(instance.name)
        if instance.pause != nil {
            return .init(kind: .resume, title: "Resume", instanceID: instance.instance_id,
                         detail: "Resume \(shownName)")
        }
        guard ["serving", "unloaded"].contains(instance.state) else { return nil }
        let paneBusy = busyInstances.contains(instance.instance_id)
        let activeRequests = (instance.active_requests ?? 0) > 0
        let liveBusy = !(server?.server.live ?? []).isEmpty
        let openBusy = !(server?.open_requests ?? []).isEmpty
        let slotsBusy = (server?.server.slots.busy.value ?? 0) > 0 && server?.server.slots.busy.state != "unavailable"
        let conditionBusy = ["working", "rebuilding_prefix", "waiting_for_slot", "loading", "draining"].contains(conditionCode)
        guard !paneBusy && !activeRequests && !liveBusy && !openBusy && !slotsBusy && !conditionBusy else {
            return nil
        }
        return .init(kind: .yieldGPU, title: "Yield GPU", instanceID: instance.instance_id,
                     detail: "Yield GPU for \(shownName) when idle")
    }
}

/// Independent read-only Unix socket stream for the bottom status line (`telemetry` + `turn` + status topics, no `machine`).
final class RunnerStatusSocket: @unchecked Sendable {
    private let queue = DispatchQueue(label: "dojo.runner.status-line")
    private let path: String
    private var fd: Int32 = -1

    init(path: String) { self.path = path }
    deinit { if fd >= 0 { close(fd) } }

    func stream() -> AsyncThrowingStream<RunnerStatusState, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let stop = DispatchSemaphore(value: 0)
            output.onTermination = { _ in stop.signal() }
            queue.async {
                defer { self.closeFD() }
                do {
                    try self.openFD()
                    let id = try self.sendWatch()
                    var state = RunnerStatusState(id: id)
                    var pending = Data()
                    var bytes = [UInt8](repeating: 0, count: 8192)
                    let deadline = DispatchTime.now() + .seconds(10)
                    while stop.wait(timeout: .now()) == .timedOut {
                        if !state.initialized && DispatchTime.now() > deadline {
                            throw RunnerStatusState.Problem.invalid
                        }
                        var poller = pollfd(fd: self.fd, events: Int16(POLLIN), revents: 0)
                        let ready = poll(&poller, 1, 150)
                        if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                        guard ready > 0 else { throw RunnerStatusState.Problem.invalid }
                        let count = recv(self.fd, &bytes, bytes.count, 0)
                        guard count > 0 else { throw RunnerStatusState.Problem.invalid }
                        pending.append(contentsOf: bytes.prefix(count))
                        var changed = false
                        while let newline = pending.firstIndex(of: 10) {
                            guard newline - pending.startIndex <= RunnerControl.answerMax else {
                                throw RunnerStatusState.Problem.invalid
                            }
                            try state.receive(Data(pending[..<newline]))
                            pending.removeSubrange(...newline)
                            changed = true
                        }
                        guard pending.count <= RunnerControl.answerMax else {
                            throw RunnerStatusState.Problem.invalid
                        }
                        if changed, state.initialized {
                            output.yield(state)
                        }
                    }
                    output.finish()
                } catch {
                    output.finish(throwing: error)
                }
            }
        }
    }

    private func closeFD() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
    }

    private func openFD() throws {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = path.utf8CString
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw RunnerStatusState.Problem.invalid
        }
        withUnsafeMutableBytes(of: &address.sun_path) {
            $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) })
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        #if canImport(Darwin)
        address.sun_len = UInt8(length)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var one: Int32 = 1
        guard fd >= 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0 else {
            throw RunnerStatusState.Problem.invalid
        }
        #else
        fd = socket(AF_UNIX, Int32(SOCK_STREAM.rawValue | SOCK_CLOEXEC.rawValue), 0)
        #endif
        guard fd >= 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw RunnerStatusState.Problem.invalid
        }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, length) }
        }
        guard connected == 0 else { throw RunnerStatusState.Problem.invalid }
    }

    private func sendWatch() throws -> String {
        let id = UUID().uuidString
        var line = try JSONSerialization.data(withJSONObject: [
            "schema": RunnerControl.schema,
            "id": id,
            "op": "watch",
            "params": ["topics": RunnerStatusState.topics],
        ])
        line.append(10)
        #if canImport(Darwin)
        let flags: Int32 = 0
        #else
        let flags = Int32(MSG_NOSIGNAL)
        #endif
        let written = line.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, flags) }
        guard written == line.count else { throw RunnerStatusState.Problem.invalid }
        return id
    }
}
