import Foundation

/// A snapshot for a single explicit save. The supervisor validates every field
/// and compares the original revision while holding the profile lock.
public struct RunnerProfileForm: Sendable, Equatable {
    public struct Field: Sendable, Equatable {
        public let key, label: String
        public var value: String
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

    var isHub: Bool { fields.first?.key == "model" }

    init(hubModel: String) {
        document = nil
        title = "Check on this computer · reads headers from Hugging Face"
        fields = [Field("model", "Model (owner/repository:TAG)", hubModel)]
            + Self.settings([:]).filter { $0.key != "idle" }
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
              let model = doc["model"] as? [String: Any], let path = model["path"] as? String else {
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
        return copy
    }

    func request(_ values: [String: String] = [:]) throws -> Data {
        let input = Dictionary(uniqueKeysWithValues: filled(values).fields.map { ($0.key, $0.value) })
        func number(_ key: String, _ label: String, minimum: UInt32 = 1) throws -> UInt32 {
            guard let n = input[key].flatMap(UInt32.init), n >= minimum else {
                throw Invalid(message: "\(label) must be a whole number of at least \(minimum).")
            }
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
            if auto { question["context"] = "auto" }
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
