import Foundation
import Testing
@testable import XHSCore

@Suite struct DeshiChangesTests {
    private let session = "worker_1"
    private let secret = String(repeating: "q", count: 32)

    private func answer(_ rows: [[String: Any]], session: String = "worker_1", schema: String = "deshi.changes.v1") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema": schema, "session_id": session, "changes": rows,
            "omitted": ["unsafe_paths": 1, "changes_over_limit": 2, "diffs": 3]
        ])
    }

    private func change(_ path: String, _ diff: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["path": path, "kind": "modified", "tool": "edit", "undone": true,
                                   "before_bytes": 4, "after_bytes": 5]
        row["diff"] = diff
        return row
    }

    private func read(_ bytes: Data, diff: Bool = false) -> DeshiChanges.Result {
        DeshiChanges.read(bytes, exit: 0, session: session, diff: diff, tokens: [secret])
    }

    @Test func onlyTheRequestedSessionAndFormat() throws {
        #expect(read(try answer([], session: "someone_else")) == .unavailable)
        #expect(read(try answer([], schema: "future")) == .unavailable)
        #expect(read(Data(repeating: 65, count: 262145)) == .unavailable)
        guard case .history(let record) = read(try answer([])) else {
            Issue.record("An empty history must be distinct from an absent history")
            return
        }
        #expect(record.files.isEmpty)
        #expect(record.skipped == 3)
        #expect(record.diffsOmitted == 3)
    }

    @Test func aSummaryNeverCarriesTheDiffAndAReviewHidesSecrets() throws {
        let bytes = try answer([change("src/a", "+line\n-\(secret)\n"), change("../outside"), change(secret)])
        guard case .history(let summary) = read(bytes), case .history(let review) = read(bytes, diff: true) else {
            Issue.record("Expected a readable history")
            return
        }
        #expect(summary.files.map(\.path) == ["src/a"])
        #expect(summary.skipped == 5)
        #expect(summary.files.first?.diff == nil)
        let file = try #require(review.files.first)
        #expect(file.undone && file.kind == .modified)
        #expect(file.beforeBytes == 4 && file.afterBytes == 5)
        #expect(file.diff?.contains("+line") == true)
        #expect(!String(describing: review).contains(secret))
    }

    @Test func ordinaryUnicodeTextSurvivesReview() throws {
        let path = "👩‍💻.md"
        let text = "+\u{feff}Review 👩‍💻\n"
        let review = read(try answer([change(path, text)]), diff: true)
        guard case .history(let record) = review else { Issue.record("Expected a text edit"); return }
        #expect(record.files.first?.path == path)
        #expect(record.files.first?.diff == text)
    }

    @Test func unsafeOrOversizedTextIsNeverRendered() throws {
        let result = read(try answer([change("a", "foo\u{1B}[31m"), change("b", String(repeating: "x", count: 16385)),
                                    change("c", "a\u{202e}b")]), diff: true)
        guard case .history(let record) = result else { Issue.record("Expected the file list"); return }
        #expect(record.files.count == 3)
        #expect(record.files.allSatisfy { $0.diff == nil })
        #expect(record.diffsOmitted == 6)
    }

    @Test func anErrorNeverDisplaysTheProgramsFreeText() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "schema": "deshi.changes.v1", "error": ["code": "workspace_mismatch", "message": secret]
        ])
        #expect(DeshiChanges.read(data, exit: 1, session: session, diff: false, tokens: []) == .wrongWorkspace)
        #expect(read(data) == .unavailable)
    }
}

extension DeshiChangesTests {
    // No other child should inherit the stand-in while this test writes it.
    @Test func aReadPassesOnlyItsSessionAndWorkspaceAndRequestsDiffsExplicitly() async {
        await #expect(processExitsWith: .success) { try await DeshiChangesTests().readApart() }
    }

    private func readApart() async throws {
        let root = fixtureDirectory.appendingPathComponent("deshi-review-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let program = root.appendingPathComponent("deshi")
        let script = #"""
        #!/bin/sh
        set -eu
        test "$DESHI_SESSION_DIR" = "/workspace with spaces/custom sessions" || exit 1
        test -z "${DOJO_TOKEN:-}${BOCKA_STORE:-}${DOJO_RUNNER_ROLE:-}" || exit 1
        test "$1" = changes && test "$2" = --session-id && test "$3" = worker_1 || exit 1
        test "$4" = -C && test "$5" = "/workspace with spaces" && test "$6" = --json || exit 1
        test "$#" = 6 || { test "$#" = 7 && test "$7" = --diff; } || exit 1
        echo "$#" >> "$HOME/args"
        echo '{"schema":"deshi.changes.v1","session_id":"worker_1","changes":[],"omitted":{"unsafe_paths":0,"changes_over_limit":0,"diffs":0}}'
        """#
        try Data(script.utf8).write(to: program)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: program.path)
        let env = ["HOME": root.path, "DESHI_SESSION_DIR": "custom sessions",
                   "DOJO_TOKEN": secret, "BOCKA_STORE": "/private", "DOJO_RUNNER_ROLE": "helper"]
        for diff in [false, true] {
            let result = await DeshiChanges.load(program: program, workspace: "/workspace with spaces", session: session,
                                                 diff: diff, tokens: [], environment: env)
            #expect(result == .history(.init(files: [], skipped: 0, diffsOmitted: 0)))
        }
        let args = try String(contentsOf: root.appendingPathComponent("args"), encoding: .utf8)
        #expect(args == "6\n7\n")
    }
}
