import Foundation

/// A snapshot for the owner. Never included in a screen read, hook response or live file.
public struct DeshiReview: Sendable {
    let pane: ObjectIdentifier
    let issue: IssueLink?
    let name: String
    let session: String?
    public var hasSession: Bool { session != nil }
    public let summary: String

    init(pane: ObjectIdentifier, info: Bus.Info, issue: IssueLink?, target: RunnerRoles.Target?, tokens: [String]) {
        self.pane = pane
        self.issue = issue?.valid == true ? issue : nil
        name = info.name
        session = info.deshiSession
        var rows = [info.name + "  ·  " + info.state.rawValue]
        if let issue, issue.valid { rows.append("Bocka  " + issue.id) }
        let role = target?.role == "helper" ? "Helper" : (target?.role == "primary" ? "Primary" : "Model")
        let model = target?.model ?? info.model
        if !model.isEmpty {
            let safe = String(model.prefix(160)).components(separatedBy: .controlCharacters).joined()
            rows.append(role + "  " + safe)
        }
        if let activity = info.activity {
            if let mode = activity.mode {
                rows.append("Permissions  " + mode.rawValue + (activity.unattended ? "  ·  unattended" : ""))
            }
            if let notice = activity.notice { rows.append(notice) }
            if let request = activity.pending {
                rows += request.paths
                if request.morePaths { rows.append("Some paths are hidden.") }
            }
            if !activity.changedPaths.isEmpty {
                rows.append("This turn  " + activity.changedPaths.joined(separator: ", ") + (activity.morePaths ? " …" : ""))
            }
        }
        if let progress = info.progress { rows.append(progress.summary(maxActive: 80)) }
        summary = Redact.apply(rows.joined(separator: "\n"), tokens: tokens).text
    }
}

extension DeshiChanges {
    /// Search only the suite location and standard install folders. The workspace cannot
    /// provide an executable by adding itself to PATH.
    static func lookup(workspace: String, session: String, diff: Bool, tokens: [String]) async -> Result {
        var folders = [NSHomeDirectory() + "/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        if let desktop = RunnerControl.ownProgram() {
            folders.insert(desktop.deletingLastPathComponent().path, at: 0)
            #if os(Linux)
            if desktop.path.hasPrefix("/usr/lib/xyntetik-dojo/") { folders.insert("/usr/bin", at: 0) }
            #endif
        }
        for folder in folders {
            let path = folder + "/deshi"
            if case .success = Relay.checkedProgram(path) {
                return await load(program: URL(fileURLWithPath: path), workspace: workspace, session: session,
                                  diff: diff, tokens: tokens)
            }
        }
        return .unavailable
    }
}

extension DeshiChanges.Result {
    public var text: String {
        switch self {
        case .unavailable: return "Saved changes unavailable. Check that Deshi supports the changes command."
        case .missing: return "No saved session found in this workspace."
        case .wrongWorkspace: return "The saved session belongs to a different workspace."
        case .unreadable: return "Deshi could not read this session."
        case .history(let record):
            var lines: [String] = []
            if record.files.isEmpty && record.skipped == 0 { lines.append("No file edits recorded.") }
            if record.skipped > 0 { lines.append("File entries omitted  \(record.skipped)") }
            if record.diffsOmitted > 0 { lines.append("Diffs omitted  \(record.diffsOmitted)") }
            for file in record.files {
                let kind = file.kind == .notCaptured ? "Snapshot unavailable" : file.kind.rawValue.capitalized
                lines.append("\(kind)  \(file.path)" + (file.undone ? "  (undone)" : ""))
                if let diff = file.diff, !diff.isEmpty { lines.append(diff) }
            }
            return lines.joined(separator: "\n")
        }
    }
}
