import Foundation

extension RunnerProfileForm {
    typealias Object = [String: Any]

    private enum Value {
        case flag, path, moe, count, real, choice
    }

    private struct Option {
        let key, label: String
        let type: Value
        init(_ key: String, _ label: String, _ type: Value) {
            self.key = key
            self.label = label
            self.type = type
        }

        func display(_ doc: Object) -> String {
            var value: Any? = doc
            for part in key.split(separator: ".") { value = (value as? Object)?[String(part)] }
            if case .flag = type, let flag = value as? Bool { return flag ? "yes" : "no" }
            return value as? String ?? (value as? NSNumber)?.stringValue ?? ""
        }

        func parse(_ text: String) throws -> Any? {
            guard !text.isEmpty else { return nil }
            switch type {
            case .flag:
                if text == "yes" || text == "no" { return text == "yes" }
            case .path:
                if text.hasPrefix("/"), text.rangeOfCharacter(from: .controlCharacters) == nil { return text }
            case .moe:
                if ["auto", "all"].contains(text) { return text }
                if let n = Int(text) { return n }
            case .count:
                if let n = Int(text) { return n }
            case .real:
                if let n = Double(text), n.isFinite { return n }
            case .choice:
                return text
            }
            throw Invalid(message: "Check \(label).")
        }
    }

    private static let options: [Option] = [
        Option("server.cpu_moe", "CPU experts (auto, all or layers)", .moe),
        Option("server.inkling2_cuda", "Inkling 2 CUDA (yes/no)", .flag),
        Option("server.qwen4_extended_context", "Experimental Qwen4 context (fixed size, yes/no)", .flag),
        Option("limits.reserve_vram_pct", "Reserve VRAM (0 to 100%)", .count),
        Option("limits.reserve_ram_pct", "Reserve RAM (0 to 100%)", .count),
        Option("limits.vram_priority", "VRAM priority (-1000 to 1000)", .count),
        Option("server.lora.path", "LoRA file", .path),
        Option("server.lora.scale", "LoRA scale (0 or more)", .real),
        Option("server.draft.source", "Draft (model, mtp, mtp_file, lookup)", .choice),
        Option("server.draft.path", "Draft file (model or mtp_file)", .path),
        Option("server.draft.k", "Draft tokens (1 to 15)", .count),
        Option("server.reasoning.budget_tokens", "Reasoning tokens (0 or more)", .count),
        Option("server.reasoning.temperature", "Reasoning temperature (0 to 2)", .real),
        Option("server.reasoning.loop_guard", "Loop guard (yes/no)", .flag),
        Option("trust.require_signed", "Require a signature (yes/no)", .flag),
        Option("trust.public_key", "Public key file", .path),
        Option("trust.bundle", "Signature bundle", .path),
        Option("request_defaults.enable_thinking", "Ask for thinking (yes/no)", .flag),
        Option("request_defaults.preserve_thinking", "Ask to keep thinking (yes/no)", .flag),
        Option("request_defaults.reasoning_effort", "Requested reasoning effort", .choice),
        Option("request_defaults.confirm_below", "Ask below probability (0 to 1)", .real)
    ]

    static func advanced(_ doc: Object) -> [Field] {
        var fields = options.map { Field($0.key, $0.label, $0.display(doc)) }
        let adapters = (doc["server"] as? Object)?["adapters"] as? [[String: String]] ?? []
        for i in 0..<min(16, adapters.count + 1) {
            let pair = i < adapters.count ? adapters[i] : [:]
            let value = pair["name"].map { $0 + "=" + (pair["path"] ?? "") } ?? ""
            fields.append(Field("adapter\(i)", "CPU adapter \(i+1) (name=/path)", value))
        }
        return fields
    }

    /// Edit only fields the owner changed. In particular keep unset, false and zero distinct.
    static func applyAdvanced(_ input: [String: String], to doc: inout Object) throws {
        func update(_ object: inout Object, _ path: ArraySlice<Substring>, _ value: Any?) {
            guard let name = path.first.map(String.init) else { return }
            if path.count == 1 { object[name] = value; return }
            var child = object[name] as? Object ?? [:]
            update(&child, path.dropFirst(), value)
            object[name] = child.isEmpty ? nil : child
        }
        for option in options {
            guard let value = input[option.key], value != option.display(doc) else { continue }
            update(&doc, option.key.split(separator: ".")[...], try option.parse(value))
        }
        var server = doc["server"] as? Object ?? [:]
        let previous = server["adapters"] as? [[String: String]] ?? []
        var adapters: [[String: String]] = []
        for i in 0..<16 {
            guard let text = input["adapter\(i)"], !text.isEmpty else { continue }
            let pair = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2, !pair[0].isEmpty, pair[1].hasPrefix("/") else {
                throw Invalid(message: "Enter the adapter name, an equals sign and its absolute path.")
            }
            let name = String(pair[0])
            adapters.append(["name": name, "path": String(pair[1])])
        }
        if adapters != previous { server["adapters"] = adapters.isEmpty ? nil : adapters }
        doc["server"] = server
    }
}
