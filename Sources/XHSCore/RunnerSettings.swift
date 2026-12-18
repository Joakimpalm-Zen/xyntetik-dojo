import Foundation

/// A snapshot of one load. The profile on disk may have been edited since launch.
enum RunnerSettings {
    struct Value: Decodable, Sendable {
        let text: String
        init(from decoder: Decoder) throws {
            let box = try decoder.singleValueContainer()
            if let value = try? box.decode(Bool.self) { text = value ? "Yes" : "No" }
            else if let value = try? box.decode(UInt64.self) { text = String(value) }
            else if let value = try? box.decode(Double.self) { text = String(value) }
            else if let value = try? box.decode(String.self) { text = RunnerControl.shown(value) }
            else { text = "Not available" }
        }
    }

    struct Asked: Decodable, Sendable {
        let source, context_mode: String?
        let context, slots, kv, gpu: Value?
    }
    struct Effective: Decodable, Sendable {
        struct Draft: Decodable { let requested, active, source, reason: Value? }
        struct Batching: Decodable { let engaged, reason: Value? }
        struct Adapter: Decodable { let loaded: Bool?; let sha256: String? }
        struct Sampling: Decodable { let preset, temperature, top_p, top_k, min_p, repeat_penalty: Value? }
        let pid, load_generation: UInt64?
        let started_at, provenance: String?
        let context, slots, kv, device, gpu, threads, template, tool_protocol: Value?
        let gpu_layers, layers: UInt64?
        let draft: Draft?
        let batching: Batching?
        let sampling: Sampling?
        let lora: Adapter?
    }
    struct Difference: Decodable, Sendable {
        let field, severity: String?
        let asked, effective, reason: Value?
    }
    struct Artifact: Decodable, Sendable {
        let path, sha256, sha256_state, check: String?
        let size_bytes: UInt64?
    }

    private static let names = ["context": "Context", "slots": "Slots", "kv": "KV cache",
                                "gpu": "GPU", "gpu_layers": "GPU layers", "draft": "Drafting",
                                "batching": "Batching", "device": "Device"]

    private static func digest(_ value: String?) -> String? {
        guard let value, value.utf8.count == 64, value.allSatisfy(\.isHexDigit) else { return nil }
        return value
    }

    typealias Group = RunnerRoles.Group

    static func rows(_ name: String, asked: Asked?, effective: Effective?, differences: [Difference],
                     artifact: Artifact?, refresh: RunnerRoles.Control) -> [Group] {
        let unknown = "Not available"
        let source = asked?.source == "override" ? "Local override" : "Launch settings"
        var rows = [Group(RunnerControl.shown(name) + " · " + source, [refresh, .init("Back", "cancelEdit")])]
        let e = effective
        if e == nil { rows.append(Group("Loaded settings are not available.")) }
        else if e?.provenance == "pending" { rows.append(Group("Waiting for device and model details.")) }
        else if e?.provenance == "failed" { rows.append(Group("Runner did not return device and model details.")) }
        var shown = Set<String>()
        func pair(_ key: String, _ left: String?, _ right: String?) {
            guard shown.insert(key).inserted else { return }
            var requested = left ?? "Default"
            if key == "context", asked?.context_mode == "auto" {
                requested = left.map { "Auto (" + $0 + ")" } ?? "Auto"
            }
            rows.append(Group(names[key] ?? RunnerControl.shown(key),
                              comparison: .init(requested: requested, loaded: right ?? unknown)))
        }
        rows.append(Group("Setting", comparison: .init(requested: "Requested", loaded: "Loaded", heading: true)))
        if let e {
            for diff in differences {
                guard let field = diff.field else { continue }
                pair(field, diff.asked?.text, diff.effective?.text)
                if let reason = diff.reason?.text {
                    rows.append(Group((diff.severity == "warning" ? "Warning · " : "Info · ") + reason))
                }
            }
            if let layers = e.gpu_layers {
                let count = String(layers) + (e.layers.map { " of " + String($0) } ?? "")
                pair("gpu_layers", asked?.gpu?.text, count)
            }
        }
        pair("context", asked?.context?.text, e?.context?.text)
        pair("kv", asked?.kv?.text, e?.kv?.text)
        pair("slots", asked?.slots?.text, e?.slots?.text)
        if !shown.contains("gpu_layers") { pair("gpu", asked?.gpu?.text, e?.gpu?.text) }
        if let draft = e?.draft {
            pair("draft", draft.requested?.text, draft.active?.text)
        }
        func fact(_ label: String, _ value: String?) {
            if let value { rows.append(Group(label + " · " + value)) }
        }
        fact("Device", e?.device?.text ?? unknown)
        fact("Threads", e?.threads?.text)
        fact("Draft source", e?.draft?.source?.text)
        if !differences.contains(where: { $0.field == "draft" }) { fact("Drafting", e?.draft?.reason?.text) }
        if !shown.contains("batching") {
            fact("Batching", e?.batching?.engaged?.text)
            fact("Batching details", e?.batching?.reason?.text)
        }
        fact("Template", e?.template?.text)
        fact("Tool protocol", e?.tool_protocol?.text)
        if let sample = e?.sampling {
            fact("Preset", sample.preset?.text)
            fact("Temperature", sample.temperature?.text)
            fact("Top P", sample.top_p?.text)
            fact("Top K", sample.top_k?.text)
            fact("Min P", sample.min_p?.text)
            fact("Repeat penalty", sample.repeat_penalty?.text)
        }
        if let adapter = e?.lora, let loaded = adapter.loaded {
            fact("LoRA", loaded ? "Loaded" : "Inactive")
            if loaded { fact("Adapter SHA-256", digest(adapter.sha256)) }
        }
        if let artifact {
            fact("Model", artifact.path.map(RunnerControl.shown))
            fact("File size", artifact.size_bytes.map { String($0) + " bytes" })
            switch artifact.check {
            case "hub_sha256": fact("Download", "All files matched the Hub SHA-256 digests")
            case "signed": fact("Model signature", "Verified by Runner")
            case "signature_unverified": fact("Model signature", "Not verified")
            case "none": fact("Model signature", "No check reported")
            default: fact("Model signature", unknown)
            }
            switch artifact.sha256_state {
            case "done":
                fact("Reported SHA-256", digest(artifact.sha256) ?? unknown)
            case "hashing": rows.append(Group("Computing SHA-256 in Runner."))
            case "changed_since_load": rows.append(Group("Warning · The model file changed after loading."))
            case "unreadable": rows.append(Group("Runner could not read the file for SHA-256."))
            default: fact("SHA-256", unknown)
            }
        }
        return rows
    }
}
