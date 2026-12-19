import Foundation

/// A read-only view of the snapshots Deshi saved for one session. Paths are labels.
/// Never open files from a reply or substitute the current checkout for missing history.
public struct DeshiChanges: Sendable, Equatable {
    public enum Result: Sendable, Equatable {
        case history(DeshiChanges), missing, wrongWorkspace, unreadable, unavailable
    }

    public enum Kind: String, Sendable, Decodable {
        case created, modified, deleted, unchanged
        case notCaptured = "not_captured"
    }

    public struct File: Equatable, Sendable {
        public let path: String
        public let kind: Kind
        public let undone: Bool
        public let beforeBytes, afterBytes: UInt64?
        public let diff: String?
    }

    public let files: [File]
    public let skipped, diffsOmitted: Int

    private struct Reply: Decodable {
        let schema: String
        let session_id: String?
        let changes: [Change]?
        let omitted: Omitted?
        let error: Failure?
        struct Failure: Decodable { let code: String }
        struct Omitted: Decodable { let unsafe_paths, changes_over_limit, diffs: Int }
        struct Change: Decodable {
            let path: String
            let kind: Kind
            let undone: Bool
            let before_bytes, after_bytes: UInt64?
            let diff: String?
        }
    }

    static let maxBytes = 256 * 1024

    static func read(_ data: Data, exit: Int32, session: String, diff: Bool, tokens: [String]) -> Result {
        guard data.count <= maxBytes, let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.schema == "deshi.changes.v1" else { return .unavailable }
        if exit != 0 {
            switch reply.error?.code {
            case "session_not_found": return .missing
            case "workspace_mismatch": return .wrongWorkspace
            case "unreadable": return .unreadable
            default: return .unavailable
            }
        }
        guard reply.session_id == session, reply.error == nil,
              let rows = reply.changes, let omitted = reply.omitted,
              [omitted.unsafe_paths, omitted.changes_over_limit, omitted.diffs].allSatisfy({ (0...Int.max / 4).contains($0) })
        else { return .unavailable }

        var files: [File] = []
        var skipped = omitted.unsafe_paths + omitted.changes_over_limit
        var omittedDiffs = omitted.diffs
        let controls = DeshiActivity.unsafeText.subtracting(CharacterSet(charactersIn: "\n\r\t"))
        for row in rows {
            guard DeshiActivity.safePath(row.path, tokens: tokens) else { skipped += 1; continue }
            var body: String?
            if diff, let text = row.diff {
                if text.utf8.count <= 16 * 1024, text.rangeOfCharacter(from: controls) == nil {
                    body = Redact.apply(text, tokens: tokens).text
                } else {
                    omittedDiffs += 1
                }
            }
            files.append(File(path: row.path, kind: row.kind, undone: row.undone, beforeBytes: row.before_bytes,
                              afterBytes: row.after_bytes, diff: body))
        }
        return .history(Self(files: files, skipped: skipped, diffsOmitted: omittedDiffs))
    }

    /// Keep --json even for the summary. Older versions reject it before they can
    /// take the word "changes" as a prompt and start work.
    static func words(session: String, workspace: String, diff: Bool) -> [String] {
        var words = ["changes", "--session-id", session, "-C", workspace, "--json"]
        if diff { words.append("--diff") }
        return words
    }

    /// The caller supplies the suite executable and the local pane's workspace and session.
    static func load(program: URL, workspace: String, session: String, diff: Bool, tokens: [String],
                     environment: [String: String] = ProcessInfo.processInfo.environment) async -> Result {
        guard SessionId.isValid(session), workspace.hasPrefix("/"), !workspace.utf8.contains(0),
              !Task.isCancelled else { return .unavailable }
        let words = words(session: session, workspace: workspace, diff: diff)
        var env = environment.filter { ["HOME", "DESHI_SESSION_DIR", "LANG"].contains($0.key) }
        // Deshi runs in the checkout. Its history reader runs in the desktop's
        // directory, and -C selects a workspace without changing directories.
        if let folder = env["DESHI_SESSION_DIR"], !folder.hasPrefix("/") {
            env["DESHI_SESSION_DIR"] = workspace + "/" + folder
        }
        let result = await Launcher.invoke(helper: program, words: words, timeout: 5, answerMax: maxBytes, environment: env)
        guard !Task.isCancelled, case .response(let bytes, let exit) = result else { return .unavailable }
        return read(bytes, exit: exit, session: session, diff: diff, tokens: tokens)
    }
}
