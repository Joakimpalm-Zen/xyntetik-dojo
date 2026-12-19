import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct DeshiReviewTests {
    @Test func aLinkedWorkerKeepsTheNameUsedForClaimsAndNotices() {
        let bus = Bus()
        let issue = IssueLink(id: "M2", store: "/original").assigned()
        _ = bus.add(name: "worker", kind: .deshi, assignment: issue.assignment)
        #expect(bus.rename("worker", to: "worker") == nil)
        #expect(bus.rename("worker", to: "changed")?.contains("Bocka") == true)
        #expect(bus.deshiReview("worker", issue: issue, target: nil) != nil)
        #expect(bus.info("changed") == nil)
        _ = bus.add(name: "free", kind: .deshi)
        #expect(bus.rename("free", to: "changed") == nil)
    }

    @Test func onlyLocalDeshiCanReadAReview() async {
        let bus = Bus()
        _ = bus.add(name: "pi", kind: .pi)
        _ = bus.add(name: "remote", kind: .deshi, host: "elsewhere")
        _ = bus.add(name: "worker", kind: .deshi)
        for name in ["pi", "remote", "missing"] {
            #expect(bus.deshiReview(name, issue: nil, target: nil) == nil)
        }
        let first = bus.deshiReview("worker", issue: nil, target: nil)
        #expect(first?.hasSession == false)
        bus.setSession("worker", "first")
        guard let review = bus.deshiReview("worker", issue: nil, target: nil) else {
            Issue.record("Expected a local review")
            return
        }
        #expect(review.hasSession)
        bus.setSession("worker", "second")
        #expect(await bus.changes(for: review, directory: "/", diff: false) == .unavailable)
    }

    @Test func aReviewConnectsTheTaskRoleAndPermissionRequestWithoutLeakingTheAddress() throws {
        let bus = Bus()
        let issue = IssueLink(id: "M2", store: "/private/plan").assigned()
        let token = bus.add(name: "worker", kind: .deshi, assignment: issue.assignment)
        let run = UUID().uuidString.lowercased()
        let target = RunnerRoles.Target(url: "http://private", model: "small", role: "helper", instance: "test")
        for (index, name) in ["UserPromptSubmit", "PermissionRequest"].enumerated() {
            let fields: [String: Any] = ["v": 1, "seq": index + 1, "hook_event_name": name, "run_id": run,
                                         "assignment_id": try #require(issue.assignment).uuidString.lowercased(),
                                         "approval_id": UUID().uuidString.lowercased(), "tool": "edit", "permission_mode": "manual",
                                         "paths": ["file.txt"], "command": "private", "session_id": "test"]
            let data = try JSONSerialization.data(withJSONObject: fields)
            #expect(bus.handle(path: "/hook", token: token, body: data).status == 200)
        }
        let review = try #require(bus.deshiReview("worker", issue: issue, target: target))
        for word in ["M2", "Helper", "small", "manual", "Review edit in the terminal", "file.txt"] {
            #expect(review.summary.contains(word))
        }
        #expect(!review.summary.contains("private"))
        #expect(bus.info("worker")?.state == .prompt)
        let other = IssueLink(id: "M2", store: "/private/plan").assigned()
        #expect(bus.deshiReview("worker", issue: other, target: target) == nil)
    }

    @Test func aPartialOrUndoneHistoryIsNeverPresentedAsAnEmptyOne() {
        let empty = DeshiChanges(files: [], skipped: 0, diffsOmitted: 0)
        let partial = DeshiChanges(files: [], skipped: 5, diffsOmitted: 0)
        #expect(DeshiChanges.Result.history(empty).text != DeshiChanges.Result.history(partial).text)
        #expect(DeshiChanges.Result.history(partial).text.contains("5"))
        let file = DeshiChanges.File(path: "a", kind: .modified, undone: true, beforeBytes: 2, afterBytes: 3, diff: "+new")
        let answer = DeshiChanges.Result.history(.init(files: [file], skipped: 0, diffsOmitted: 2)).text
        #expect(answer.contains("undone") && answer.contains("+new") && answer.contains("2"))
    }
}
