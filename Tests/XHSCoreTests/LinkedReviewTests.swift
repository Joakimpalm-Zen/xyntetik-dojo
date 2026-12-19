import BockaCore
import Foundation
import Testing
@testable import XHSCore

@Suite @MainActor struct LinkedReviewTests {
    private let link = IssueLink(id: "M2", store: "/original").assigned()

    private func start(_ bus: Bus) throws -> DeshiReview {
        _ = bus.add(name: "worker", kind: .deshi, assignment: link.assignment)
        return try #require(bus.deshiReview("worker", issue: link, target: nil))
    }

    private func task(_ title: String = "Work") -> Item {
        Item(id: "M2", title: title, kind: .segment, project: "M", parent: "M", rank: 1)
    }

    @Test func anOpenPlanShowsTheClaimAndQuestionEvenBeforeThereIsASession() async throws {
        let bus = Bus()
        let review = try start(bus)
        var item = task()
        item.claimedBy = "worker"
        item.claimed = "2026-01-03"
        item.status = .partial
        item.statusNote = "Waiting for review"
        item.hold = "Check scope"
        item.ownerDecision = "Which option?"
        item.ownerOptions = [OwnerOption("First", why: "Small")]
        item.ownerProblem = "Timing"
        let answer = LinkedItemLookup.item(LinkedItem(item), .plan)
        bus.openItem = { issue in
            #expect(issue == self.link)
            return answer
        }
        let text = await bus.activityDetails(for: review, directory: "/", diff: false)
        for word in ["M2", "Work", "partial", "Waiting for review", "Check scope", "worker",
                     "2026-01-03", "Which option?", "First", "Small", "Timing", "No saved session"] {
            #expect(text.contains(word))
        }
        #expect(!text.contains("/original"))
    }

    @Test func completionAndEvidenceComeFromThePlanAndAreSafeToDisplay() {
        let secret = String(repeating: "q", count: 32)
        var item = task("Part\n\u{202e}two " + secret)
        item.status = .done
        item.evidence = ["pr:42", "file:test", "test:" + secret]
        let answer = LinkedItemLookup.item(LinkedItem(item), .copy(asOf: "yesterday", hostAway: true))
        let remote = IssueLink(id: "M2", store: "ssh://example/plan")
        let text = remote.reviewText(answer, tokens: [secret])
        for word in ["copy", "yesterday", "offline", "done", "Evidence given", "pr:42", "file:test"] {
            #expect(text.contains(word))
        }
        #expect(!text.contains(secret) && !text.contains("verified"))
        #expect(!text.contains("\u{202e}") && !text.contains("Part\n"))
        #expect(!link.reviewText(.unavailable("private path"), tokens: []).contains("private"))
        #expect(link.reviewText(.missing, tokens: []) != link.reviewText(.retired, tokens: []))
        #expect(!IssueLink(id: "M3", store: "/other").reviewText(answer, tokens: []).contains("Part"))
    }

    @Test func planFieldsHaveDisplayLimitsIncludingTheIdentifier() {
        let secret = "private" + String(repeating: "x", count: 40)
        let issue = IssueLink(id: secret, store: "/original")
        var item = task(String(repeating: "a", count: 5000))
        item.id = secret
        item.ownerOptions = (1...11).map { OwnerOption("Choice " + String($0)) }
        item.evidence = (1...13).map { "pr:" + String($0) }
        let text = issue.reviewText(.item(LinkedItem(item), .plan), tokens: [secret])
        #expect(!text.contains(secret) && text.utf8.count < 1024)
        #expect(text.contains("Choice 10") && !text.contains("Choice 11"))
        #expect(text.contains("pr:12") && !text.contains("pr:13"))
        #expect(!issue.reviewText(.missing, tokens: [secret]).contains(secret))
    }

    @Test func aTitleEndsBetweenCharacters() {
        let prefix = String(repeating: "a", count: 507)
        let item = task(prefix + "👨‍👧 and family")
        let text = link.reviewText(.item(LinkedItem(item), .plan), tokens: [])
        #expect(text.contains(prefix + "…"))
    }

    @Test func aLocalPlanStillOpeningCanBeReadFromItsFolder() async throws {
        let bus = Bus()
        let review = try start(bus)
        bus.openItem = { _ in .unavailable("loading") }
        let answer = LinkedItemLookup.item(LinkedItem(task()), .plan)
        let text = await bus.activityDetails(for: review, directory: "/", diff: false) { _ in answer }
        #expect(text.contains("Work"))
    }

    @Test func aClosedRemotePlanWithoutACopyStaysUnavailable() async throws {
        let cache = fixtureDirectory.appendingPathComponent(UUID().uuidString)
        let remote = IssueLink(id: "M2", store: "ssh://example.org/plan").assigned()
        let bus = Bus()
        _ = bus.add(name: "worker", kind: .deshi, assignment: remote.assignment)
        let review = try #require(bus.deshiReview("worker", issue: remote, target: nil))
        let text = await bus.activityDetails(for: review, directory: "/", diff: false) { issue in
            LinkedItemLookup.read(store: issue.store, id: issue.id, environment: ["BOCKA_CACHE_DIR": cache.path])
        }
        #expect(text.contains("unavailable") && !text.contains("example.org"))
        #expect(!FileManager.default.fileExists(atPath: cache.path))
    }

    @Test func anOpenPlanTakesPrecedenceOverAnEarlierReadOfTheFolder() async throws {
        let bus = Bus()
        let review = try start(bus)
        let now = LinkedItemLookup.item(LinkedItem(task("Fresh")), .plan)
        let old = LinkedItemLookup.item(LinkedItem(task("Old")), .plan)
        var looks = 0
        bus.openItem = { _ in
            looks += 1
            return looks == 1 ? nil : now
        }
        let text = await bus.activityDetails(for: review, directory: "/", diff: false) { issue in
            #expect(!Thread.isMainThread)
            #expect(issue.store == "/original" && issue.id == "M2")
            return old
        }
        #expect(looks == 2 && text.contains("Fresh") && !text.contains("Old"))
    }

    @Test func replacingAPaneDiscardsALateAnswer() async throws {
        let bus = Bus()
        let review = try start(bus)
        let old = LinkedItemLookup.item(LinkedItem(task("Old")), .plan)
        let text = await bus.activityDetails(for: review, directory: "/", diff: false) { _ in
            await MainActor.run {
                bus.remove("worker")
                _ = bus.add(name: "worker", kind: .deshi)
            }
            return old
        }
        #expect(text == "Activity unavailable.")
    }
}
