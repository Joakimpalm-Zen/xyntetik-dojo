import Foundation
import BockaCore
import Testing
@testable import XHSCore

@MainActor @Suite struct ClaimLabelTests {
    let bus = Bus()
    let token: String
    init() {
        token = bus.add(name: "worker", kind: .codex, io: MockIO())
    }

    @discardableResult
    func label(_ text: String, fromBocka: Bool = false) -> String? {
        var request = ["text": text]
        if fromBocka { request["source"] = "bocka" }
        let reply = bus.handle(path: "/label", token: token, body: body(request))
        return json(reply.body)["label"] as? String
    }

    @Test func aRefreshDoesNotReplaceOrClearThePanesNote() {
        label("review")
        #expect(label("T1, T2", fromBocka: true) == "review")
        #expect(label("", fromBocka: true) == "review")
        #expect(bus.info("worker")?.label == "review")
    }

    @Test func aClaimComesOnlyFromTheCurrentOpenListAndFollowsTheName() throws {
        let items = [("T2.1", "worker"), ("T3", "worker"), ("T4", "other"), ("T5", "worker")].map { id, worker in
            Item(id: id, title: id, kind: .assignment, project: "T", rank: 0,
                 status: id == "T3" ? .done : .open, claimedBy: worker)
        }
        let claims = ClaimLabels.snapshot(items)
        bus.setClaims(claims)
        #expect(label("review") == "T2.1, T5 · review")
        #expect(label("T2.1, T3 +2") == "T2.1, T5 · review")
        #expect(label("T3, T4 · waiting") == "T2.1, T5 · waiting")
        #expect(bus.rename("worker", to: "other") == nil)
        #expect(bus.info("other")?.label == "T4 · waiting")
        bus.setClaims([:])
        #expect(bus.info("other")?.label == "waiting")
        bus.setClaims(["other": ["T6"]])
        #expect(label("") == "T6")
        #expect(bus.info("other")?.label == "T6")
        let result = bus.handle(path: "/panes", token: token, body: body([:]))
        #expect((json(result.body)["panes"] as? [[String: Any]])?.first?["label"] as? String == "T6")
    }

    @Test func remotePanesKeepTheirOwnTextAndFailuresRemoveDerivedIDs() {
        let remote = bus.add(name: "away", kind: .claude, host: "remote", io: MockIO())
        _ = bus.handle(path: "/label", token: remote, body: body(["text": "review"]))
        bus.setClaims(["worker":["T1"], "away":["T2"]])
        #expect(bus.info("away")?.label == "review")
        label("waiting")
        bus.setClaims(nil)
        #expect(bus.info("worker")?.label == "waiting")
        #expect(label("T3, T4") == "waiting")
    }

    @Test func aMissingPlanClearsClaimsWithoutRunningACommand() throws {
        let dir = fixtureDirectory.appendingPathComponent(UUID().uuidString)
        let env = ["BOCKA_STORE": dir.path, "PATH": ""]
        #expect(ClaimLabels.read(environment: env) == nil)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("items"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(ClaimLabels.read(environment: env) == [:])
    }

    @Test func hostedPushWorksWithoutOutsideAccess() {
        bus.planNotice(to: "worker", text: "T2 changed")
        #expect(bus.info("worker")?.queued == 1)
        #expect(bus.handle(path: "/outside/send", token: nil, body: body([:])).status != 200)
    }

    @Test func aQuietWindowStartsNoPlanReadsBetweenBackstops() {
        var clock = Date()
        var reads = 0
        bus.now = { clock }
        bus.readClaims = { complete in
            reads += 1
            complete(["worker": ["T1"]])
        }
        bus.followClaims()
        bus.tick()
        #expect(reads == 1)
        label("review")
        for _ in 1...299 { clock += 1; bus.tick() }
        #expect(reads == 1)
        clock += 1
        bus.tick()
        #expect(reads == 2)
        label("T1", fromBocka: true)
        label("T2", fromBocka: true)
        bus.tick()
        #expect(reads == 3)
        _ = bus.add(name: "second", kind: .claude)
        bus.tick()
        #expect(reads == 4)
        _ = bus.rename("second", to: "other")
        bus.tick()
        #expect(reads == 5)
        bus.remove("other")
        bus.tick()
        #expect(reads == 6)
        bus.remove("worker")
        clock += 600
        bus.tick()
        #expect(reads == 6)
    }

    @Test func aSignalDuringAReadDiscardsTheOldReply() {
        var pending: [@MainActor @Sendable (ClaimLabels.Snapshot?) -> Void] = []
        bus.readClaims = { pending.append($0) }
        bus.followClaims()
        bus.tick()
        label("", fromBocka: true)
        bus.tick()
        #expect(pending.count == 1)
        pending.removeFirst()(["worker": ["T1"]])
        #expect(bus.info("worker")?.label == "")
        bus.tick()
        #expect(pending.count == 1)
        pending.removeFirst()(["worker": ["T2"]])
        #expect(bus.info("worker")?.label == "T2")
    }
}
