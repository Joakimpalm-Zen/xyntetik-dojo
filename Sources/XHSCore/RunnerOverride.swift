/// Only the controller reads the local file. These are its display-safe fields.
/// The override on a running instance may predate the one on disk.
struct RunnerOverride: Decodable, Sendable {
    let state, file, reason: String?
    let args, env_names: [String]?
    let saved_present: Bool?

    var takesPrimary: Bool { state == "active" || state == "invalid" }

    var lines: [String] {
        let show = RunnerControl.shown
        switch state {
        case "active":
            var text = ["Local override active · Primary", "File · " + show(file ?? "unknown")]
            if let args, !args.isEmpty { text.append("Arguments · " + show(args.joined(separator: " "))) }
            if let env_names, !env_names.isEmpty { text.append("Environment names · " + show(env_names.joined(separator: ", "))) }
            return text
        case "invalid":
            return ["Local override invalid · Primary cannot start", show(reason ?? "Check the local override file.")]
        case "saved": return ["Local override off · local.saved"]
        default: return []
        }
    }

    var action: RunnerRoles.Control? {
        switch state {
        case "active", "invalid":
            return saved_present == true ? nil : .init("Disable local override", "override.off")
        case "saved": return .init("Enable local override", "override.on")
        default: return nil
        }
    }
}
