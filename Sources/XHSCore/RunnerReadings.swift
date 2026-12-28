import Foundation

/// Parts of one memory pool, as fractions of its total. A missing bar has
/// no quantitative meaning. The accompanying text always stands on its own.
public struct RunnerMeter: Sendable, Equatable {
    public let runner, other: Double
}

struct RunnerReadings: Decodable, Sendable {
    let telemetry: [Server]
    let machine: Machine?
    // A standalone telemetry fixture has no operations. The watch supplies them separately.
    enum CodingKeys: CodingKey { case telemetry, machine }
    var pulls: [RunnerOperation] = []
    var recent: [Trace] = []

    struct Measure: Decodable, Sendable {
        let value: Double?
        let unit: String
        let at: String?
        let source, state: String
        let reason: String?

        func bytes(allowEstimate: Bool = false) -> Double? {
            guard unit == "bytes", state == "measured" || (allowEstimate && state == "estimated"), let value, value >= 0, value.isFinite else { return nil }
            return value
        }

        static func size(_ bytes: Double) -> String {
            for (scale, suffix) in [(1073741824.0, "GiB"), (1048576.0, "MiB"), (1024.0, "KiB")] where bytes >= scale {
                return String(format: "%.2f ", bytes / scale) + suffix
            }
            return String(format: "%.0f B", bytes)
        }

        func age(at now: Date) -> String {
            let parser = ISO8601DateFormatter()
            let source = at ?? ""
            var date = parser.date(from: source)
            if date == nil {
                parser.formatOptions.insert(.withFractionalSeconds)
                date = parser.date(from: source)
            }
            return date.map { ", " + String(max(0, Int(now.timeIntervalSince($0)))) + " s ago" } ?? ""
        }

        func text(at now: Date) -> String {
            guard let value, value.isFinite, value >= 0, ["stale", "estimated", "measured"].contains(state) else {
                return "Not available" + (reason.map { " (" + RunnerControl.shown($0) + ")" } ?? "")
            }
            var number = String(format: "%.3g", value)
            switch unit {
            case "bytes": number = Self.size(value)
            case "percent": number += "%"
            case "ratio":
                guard value <= 1 else { return "Not available" }
                number = String(format: "%.1f%%", value * 100)
            case "tok_s": number += " tok/s"
            case "seconds": number = String(format: "%.4g s", value)
            case "ms": number += " ms"
            case "tokens": number = String(format: "%.0f", value)
            case "watts": number += " W"
            case "celsius": number += " °C"
            case "slots", "cores": number = String(format: "%.0f", value)
            default: break
            }
            if state == "stale" {
                let age = age(at: now)
                return number + " (stale" + age + ")"
            }
            return state == "estimated" ? number + " (estimated)" : number
        }
    }

    struct Bar: Decodable, Sendable {
        let memory, device: String?
        let mode: String
        let total, this_runner, other, free: Measure
        var budget_bytes: Double?

        var meter: RunnerMeter? {
            let unified = memory == "unified"
            guard mode == "live", let size = total.bytes(), size > 0, let used = this_runner.bytes(),
                  let rest = other.bytes(allowEstimate: unified), let available = free.bytes(allowEstimate: unified),
                  used + rest + available == size else { return nil }
            return RunnerMeter(runner: used / size, other: rest / size)
        }

        func row(at date: Date) -> RunnerRoles.Group {
            let pool = RunnerReadings.pool(memory, device)
            let summary = "Runner " + this_runner.text(at: date) + " · other " + other.text(at: date)
            let budget = budget_bytes.map { " · budget " + Measure.size($0) } ?? ""
            return .init(pool + " · " + summary + " · free " + free.text(at: date) + " of " + total.text(at: date) + budget, meter: meter)
        }
    }

    private static func pool(_ name: String?, _ device: String?) -> String {
        let label = ["vram": "VRAM", "host_ram": "Host RAM", "unified": "Unified memory"][name ?? ""] ?? "Memory"
        return label + (device.map { " · " + RunnerControl.shown($0) } ?? "")
    }

    struct Estimate: Decodable, Sendable {
        struct Part: Decodable { let code: String; let bytes: Double }
        let memory, device, short_message: String?
        let parts: [Part]
        let total, free: Measure
        let short_bytes: Double?

        func row(at date: Date) -> RunnerRoles.Group {
            let required = parts.reduce(0) { $0 + $1.bytes }
            let size = total.value ?? 0
            let need = parts.isEmpty ? "Unknown requirement" : Measure.size(required) + " required"
            let breakdown = parts.map { RunnerControl.shown($0.code.replacingOccurrences(of: "_", with: " ")) + " " + Measure.size($0.bytes) }
            let detail = (breakdown.isEmpty ? "" : " · " + breakdown.joined(separator: " · ")) + (short_message.map { " · " + RunnerControl.shown($0) } ?? "")
            let meter = !parts.isEmpty && required >= 0 && size > 0 && required <= size && total.unit == "bytes" &&
                ["estimated", "measured"].contains(total.state) ? RunnerMeter(runner: required / size, other: 0) : nil
            let title = "Estimated " + RunnerReadings.pool(memory, device) + " · " + need
            return .init(title + " · " + free.text(at: date) + " free of " + total.text(at: date) + detail, meter: meter)
        }
    }

    struct Server: Decodable, Sendable {
        struct Condition: Decodable { let message: String; var code: String? = nil }
        struct OpenRequest: Decodable { let request_id: String }
        var open_requests: [OpenRequest]?
        var key: String? { instance_id ?? endpoint_id }
        struct Slots: Decodable { let busy, total: Measure }
        struct File: Decodable { let in_memory: Measure; let size_bytes: Double; let storage: String? }
        struct Release: Decodable { let cause, message, measured_at: String }
        struct Memory: Decodable { let bars: [Bar]; let model_file: File?; let release: Release? }
        struct Activity: Decodable {
            struct Pane: Decodable { let pane_name, role, open_since: String; let slot: Int? }
            let unclaimed_slots: Int?
            let panes: [Pane]
        }
        let activity: Activity?
        struct Live: Decodable { let slot: Int; let phase: String; let prompt_done, prompt_tokens, generated: Int? }
        let name: String
        let instance_id, endpoint_id: String?
        let condition: Condition
        let slots: Slots
        let memory: Memory?
        let live: [Live]?
        var loaded_context: UInt64?
        var loaded_gpu_layers: UInt64?

        func rows(at date: Date) -> [RunnerRoles.Group] {
            let title = RunnerControl.shown(name) + " · " + RunnerControl.shown(condition.message)
            let use = slots.busy.text(at: date) + " of " + slots.total.text(at: date) + " slots busy"
            var rows = [RunnerRoles.Group(title + " · " + use)]
            let current = slots.busy.state == "measured"
            let requests = activity?.panes ?? []
            for pane in requests {
                let name = RunnerControl.shown(pane.pane_name) + " · " + RunnerControl.shown(pane.role)
                let slot = current ? pane.slot.map { " · slot \($0)" } ?? "" : ""
                rows.append(.init(name + " · request since " + RunnerControl.shown(pane.open_since) + slot))
            }
            if current, let n = activity?.unclaimed_slots, n > 0 {
                rows.append(.init(n == 1 ? "1 busy slot without a pane report" : "\(n) busy slots without pane reports"))
            }
            for work in current ? live ?? [] : [] {
                var line = "Slot \(work.slot) · " + RunnerControl.shown(work.phase)
                if let done = work.prompt_done, let n = work.prompt_tokens { line += " · prompt \(done)/\(n)" }
                if let count = work.generated { line += " · \(count) generated" }
                rows.append(.init(line))
            }
            for bar in memory?.bars ?? [] { rows.append(bar.row(at: date)) }
            if let file = memory?.model_file {
                let storage = file.storage.map { " · " + RunnerControl.shown($0) } ?? ""
                rows.append(.init("Model file · " + file.in_memory.text(at: date) + " of " + Measure.size(file.size_bytes) + " in memory" + storage))
            }
            if let release = memory?.release {
                let cause = ["yield": "Pause", "idle_unload": "Idle unload"][release.cause] ?? "Memory check"
                rows.append(.init(cause + " · " + RunnerControl.shown(release.measured_at) + " · " + RunnerControl.shown(release.message)))
            }
            return rows
        }
    }

    struct Machine: Decodable, Sendable {
        struct GPU: Decodable {
            let name: String?
            let utilization_pct, power_w, temperature_c: Measure
            let memory_activity_pct, power_limit_w, vram_total_bytes, vram_used_bytes: Measure?
        }
        let gpus: [GPU]
        let ram_total_bytes, ram_available_bytes, load_1m, cores: Measure
    }

    func rows(at date: Date) -> [RunnerRoles.Group] {
        var rows = telemetry.flatMap { $0.rows(at: date) }
        if rows.isEmpty { rows.append(.init("No local servers to monitor.")) }
        if let m = machine {
            let ram = m.ram_available_bytes.text(at: date) + " of " + m.ram_total_bytes.text(at: date) + " available"
            let load = m.load_1m.text(at: date) + " on " + m.cores.text(at: date) + " cores"
            rows.append(.init("This computer · " + ram + " · 1 min load " + load))
            for gpu in m.gpus {
                let busy = RunnerControl.shown(gpu.name ?? "GPU") + " · " + gpu.utilization_pct.text(at: date) + " busy"
                let limit = gpu.power_limit_w.map { " · limit " + $0.text(at: date) } ?? ""
                rows.append(.init(busy + " · " + gpu.power_w.text(at: date) + limit + " · " + gpu.temperature_c.text(at: date)))
                var memory = "VRAM"
                if let used = gpu.vram_used_bytes, let total = gpu.vram_total_bytes {
                    memory += " " + used.text(at: date) + " of " + total.text(at: date)
                }
                if let activity = gpu.memory_activity_pct { memory += " · memory activity " + activity.text(at: date) }
                if memory != "VRAM" { rows.append(.init(memory)) }
            }
        }
        return rows
    }
}
