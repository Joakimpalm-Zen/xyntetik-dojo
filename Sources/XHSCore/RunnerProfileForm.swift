import Foundation

/// A snapshot for a single explicit save. The supervisor validates every field
/// and compares the original revision while holding the profile lock.
public struct RunnerProfileForm: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public let key, label: String
        public var value: String
        public var disabledReason: String?
        public var file: Bool { ["path", "server.lora.path", "server.draft.path", "trust.public_key", "trust.bundle"].contains(key) }

        var page: Int {
            switch key {
            case "gpu", "server.cpu_moe", "server.inkling2_cuda", "server.qwen4_extended_context": return 1
            default:
                if key.hasPrefix("limits.") { return 1 }
                if key.hasPrefix("server.lora.") || key.hasPrefix("adapter") { return 2 }
                if key.hasPrefix("server.draft.") || key.hasPrefix("server.reasoning.") { return 3 }
                if key.hasPrefix("trust.") { return 4 }
                if key.hasPrefix("request_defaults.") { return 5 }
                return 0
            }
        }

        var option: String {
            switch key {
            case "gpu", "kv", "context", "slots": return "server." + key
            case "idle": return "server.idle_unload_s"
            case "path": return "model.path"
            default:
                if key.hasPrefix("adapter") { return "server.adapters" }
                if key.hasPrefix("server.") { return key.split(separator: ".").prefix(2).joined(separator: ".") }
                return key
            }
        }

        init(_ key: String, _ label: String, _ value: String = "") {
            self.key = key
            self.label = label
            self.value = value
        }
    }

    struct Invalid: Error { let message: String }
    private static let identifier = try! NSRegularExpression(pattern: #"\A[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\z"#)
    private let document: Data?
    public let title: String
    public private(set) var fields: [Field]

    var page = 0
    static let pages = ["Model", "Placement and memory", "LoRA and CPU adapters", "Drafting and reasoning",
                        "Signature verification", "Request defaults · the harness decides which to send"]
    public var visibleFields: [Field] { isHub ? fields : fields.filter { $0.page == page } }

    struct Availability: Decodable, Equatable, Sendable {
        let field, available: String
        let reason: String?
        let choices: [Choice]?
        struct Choice: Decodable, Equatable, Sendable {
            let value, available: String
            let reason: String?
        }
    }

    mutating func checked(_ results: [Availability]) {
        for i in fields.indices {
            let field = fields[i]
            // A conflicting value must stay editable so the owner can remove it.
            let denied = results.first { $0.field == field.option && $0.available == "no" }
            fields[i].disabledReason = field.value.isEmpty ? denied.map { RunnerControl.shown($0.reason ?? "Unavailable") } : nil
        }
    }

    func optionsRequest() throws -> Data {
        guard let request = try JSONSerialization.jsonObject(with: request()) as? Object,
              let doc = request["profile"] as? Object else { throw Invalid(message: "Enter a local model.") }
        return try JSONSerialization.data(withJSONObject: ["profile": doc])
    }

    var isHub: Bool { fields.first?.key == "model" }

    init(hubModel: String) {
        document = nil
        title = "Check on this computer · reads headers from Hugging Face"
        fields = [Field("model", "Model (owner/repository:TAG)", hubModel)]
            + Self.settings([:]).filter { $0.key != "idle" }.map { field in
                field.key == "context" ? Field("context", "Context (tokens or blank)") : field
            }
    }

    init(path: String = "") {
        document = nil
        title = "New local profile"
        fields = [Field("id", "Profile ID"), Field("path", "Absolute GGUF path", path)] + Self.settings([:]) + Self.advanced([:])
    }

    init(document: Data) throws {
        guard let doc = try JSONSerialization.jsonObject(with: document) as? [String: Any],
              doc["schema"] as? String == "dojo.runner.profile.v1",
              let id = doc["profile_id"] as? String, doc["revision"] is UInt64,
              let model = doc["model"] as? [String: Any],
              let path = model["path"] as? String ?? (model["source"] as? String == "hub" ? model["repo"] as? String : nil) else {
            throw Invalid(message: "Cannot read this profile. Refresh to try again.")
        }
        self.document = document
        title = RunnerControl.shown("Edit " + id + " · " + path)
        fields = Self.settings(doc["server"] as? [String: Any] ?? [:]) + Self.advanced(doc)
    }

    private static func settings(_ server: [String: Any]) -> [Field] {
        let context = server["context"] as? [String: Any]
        let gpu = server["gpu"] as? [String: Any]
        let placement = (gpu?["layers"] as? Int).map(String.init) ?? (gpu?["mode"] as? String)
        return [
            Field("context", "Context (tokens, auto or blank)", (context?["tokens"] as? Int).map(String.init) ?? (context?["mode"] as? String == "auto" ? "auto" : "")),
            Field("kv", "KV cache (auto, f16, q8, k8v4, fp4)", server["kv"] as? String ?? "auto"),
            Field("gpu", "GPU layers (auto, off or a number)", placement ?? "auto"),
            Field("slots", "Slots", String(server["slots"] as? Int ?? 1)),
            Field("idle", "Idle unload in seconds (blank to disable)", (server["idle_unload_s"] as? Int).map(String.init) ?? "")
        ]
    }

    func filled(_ values: [String: String]) -> Self {
        var copy = self
        for i in fields.indices {
            if let value = values[fields[i].key] { copy.fields[i].value = value }
        }
        if copy.fields != fields {
            for i in copy.fields.indices { copy.fields[i].disabledReason = nil }
        }
        return copy
    }

    func request(_ values: [String: String] = [:]) throws -> Data {
        let input = Dictionary(uniqueKeysWithValues: filled(values).fields.map { ($0.key, $0.value) })
        func number(_ key: String, _ label: String, minimum: UInt32 = 1) throws -> UInt32 {
            guard let n = input[key].flatMap(UInt32.init), n >= minimum else {
                throw Invalid(message: "\(label) must be a whole number of at least \(minimum).")
            }
            guard n <= Int32.max else { throw Invalid(message: "\(label) must be at most \(Int32.max).") }
            return n
        }
        let slots = try number("slots", "Slots")
        guard slots <= 16 else { throw Invalid(message: "Choose 1 to 16 slots.") }
        let auto = input["context"] == "auto"
        let tokens = auto || input["context"] == "" ? nil : try number("context", "Context")
        guard let kv = input["kv"], ["auto", "f16", "q8", "k8v4", "fp4"].contains(kv)
            else { throw Invalid(message: "Choose a listed KV cache format.") }
        let placement = input["gpu"] ?? ""
        let layers = ["auto", "off"].contains(placement) ? nil : try number("gpu", "GPU layers")
        if let layers, layers > 100_000 { throw Invalid(message: "Choose at most 100000 GPU layers.") }
        if isHub {
            let model = input["model"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard model.split(separator: "/", omittingEmptySubsequences: false).count == 2,
                  !model.hasPrefix("/"), !model.hasSuffix("/"),
                  model.utf8.allSatisfy({ (33...126).contains($0) && ![64, 63, 35, 92].contains($0) })
            else { throw Invalid(message: "Enter owner/repository with an optional :TAG, without a URL or credentials.") }
            var question: [String: Any] = ["model": model, "slots": slots, "kv": kv, "gpu": placement]
            if auto { throw Invalid(message: "Use a token count or leave context blank for a header check.") }
            if let tokens { question["context"] = tokens }
            if let layers { question["gpu"] = layers }
            return try JSONSerialization.data(withJSONObject: question)
        }
        var body: [String: Any] = [:]
        var doc: [String: Any]
        if let document {
            guard let original = try JSONSerialization.jsonObject(with: document) as? [String: Any],
                  let revision = original["revision"] as? UInt64 else { throw Invalid(message: "Missing profile revision.") }
            body["base_revision"] = revision
            doc = original
        } else {
            guard let id = input["id"],
                  Self.identifier.firstMatch(in: id, range: NSRange(id.startIndex..., in: id)) != nil
                else { throw Invalid(message: "Use a short profile ID with letters, numbers, underscores, dots or hyphens.") }
            guard let path = input["path"], path.hasPrefix("/"), !path.contains("="),
                  path.rangeOfCharacter(from: .controlCharacters) == nil
                else { throw Invalid(message: "Enter an absolute model path without equals signs or control characters.") }
            doc = ["schema": "dojo.runner.profile.v1", "profile_id": id, "model": ["path": path]]
        }
        var server = doc["server"] as? [String: Any] ?? [:]
        server["slots"] = slots
        server.removeValue(forKey: "idle_unload_s")
        if input["idle"] != "" {
            guard slots == 1 else { throw Invalid(message: "Idle unload requires one slot.") }
            server["idle_unload_s"] = try number("idle", "Idle unload", minimum: 0)
        }
        server.removeValue(forKey: "context")
        if auto { server["context"] = ["mode": "auto"] }
        if let tokens { server["context"] = ["mode": "fixed", "tokens": tokens] as [String: Any] }
        server["kv"] = kv
        if let layers {
            server["gpu"] = ["mode": "layers", "layers": layers] as [String: Any]
        } else {
            server["gpu"] = ["mode": placement]
        }
        doc["server"] = server
        try Self.applyAdvanced(input, to: &doc)
        body["profile"] = doc
        return try JSONSerialization.data(withJSONObject: body)
    }
}
