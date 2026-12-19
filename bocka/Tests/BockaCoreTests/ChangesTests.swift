import Foundation
import Testing
@testable import BockaCore

/// An agent sees what others changed since its last look (bocka changes, the brief), and the app
/// tells the session that should act when the owner changes an item (Push, DojoSend).
@Suite struct ChangesTests {
    /// A clock the test moves, for the log's times and the looks.
    final class Clock {
        var date = ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!
        var text: String { ISO8601DateFormatter().string(from: date) }
        func pass(_ seconds: Double) { date = date.addingTimeInterval(seconds) }
    }

    struct Plan {
        let root: URL
        let clock = Clock()
        var dir: URL { root.appendingPathComponent("plan") }
        var config: BockaConfig { BockaConfig(dir: root.appendingPathComponent("config")) }

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-changes-\(UUID().uuidString)")
            try StoreFolder.create(at: root.appendingPathComponent("plan"))
            var maker = try writer("cli")
            try maker.createProject("T", title: "Test")
            for title in ["Held", "Asked", "Closed", "Spare"] { try maker.create(parent: "T", title: title) }
        }

        func writer(_ actor: String) throws -> Mutator {
            let clock = clock
            return try testMutator(dir: dir, actor: actor, now: { clock.text })
        }

        func look(_ agent: String, all: Bool = false) -> [ChangeRow] {
            ChangeCursor.look(dir, agent: agent, config: config, now: clock.date, all: all).rows
        }

        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    @Test func aReleasedHoldAnOwnerAnswerAndAClosedItemEachShowOnceForASecondAgent() throws {
        let plan = try Plan()
        defer { plan.remove() }
        var fable = try plan.writer("fable")
        try fable.setHold("T1", "waits on the owner")
        try fable.setOwnerDecision("T2", "Keep it?", options: [OwnerOption("Keep it", why: "it costs nothing"), OwnerOption("Drop it")])
        plan.clock.pass(60)
        _ = plan.look("fable")
        plan.clock.pass(60)
        var owner = try plan.writer(Actor.app)
        try owner.setHold("T1", nil)
        try owner.answerDecision("T2", "Keep it")
        var builder = try plan.writer("builder")
        try builder.claim("T3", as: "builder")
        try builder.setStatus("T3", .done, evidence: ["pr:63"])
        plan.clock.pass(60)

        let rows = plan.look("fable")
        #expect(rows.map(\.id) == ["T3", "T3", "T2", "T1"], "\(rows.map(\.line))")
        let lines = rows.map(\.line)
        #expect(lines.contains { $0.hasPrefix("* ") && $0.contains("owner T1 hold removed") })
        #expect(lines.contains { $0.hasPrefix("* ") && $0.contains("owner T2 the owner answered: Keep it") })
        #expect(lines.contains { $0.hasPrefix("  ") && $0.contains("builder T3 claimed by builder") })
        #expect(lines.contains { $0.hasSuffix("builder T3 status: open to done; evidence: [pr:63]; released (was builder)") }, "\(lines)")
        // Nothing twice
        plan.clock.pass(60)
        #expect(plan.look("fable").isEmpty)
        // Each agent has its own look: builder's first look lists what the others did, never its own
        let theirs = plan.look("builder")
        #expect(!theirs.isEmpty && !theirs.contains { $0.actor == "builder" })
    }

    @Test func aLineThatSyncsInLateWithAnOlderTimeIsListedOnce() throws {
        let plan = try Plan()
        defer { plan.remove() }
        plan.clock.pass(3600)
        _ = plan.look("fable")
        // Another machine wrote it half an hour before that look; the sync client brings it in only now
        let late = LogEntry(time: Changes.time(plan.clock.text, minus: 1800), actor: Actor.app, op: "set_hold", ids: ["T4"],
                            changes: [FieldChange(id: "T4", field: "hold", before: nil, after: .text("from the laptop"))])
        try ChangeLog.append(late, to: plan.dir)
        plan.clock.pass(60)
        #expect(plan.look("fable").map(\.text) == ["held: from the laptop"])
        plan.clock.pass(60)
        #expect(plan.look("fable").isEmpty)
    }

    @Test func aFirstLookListsTheLastDayAndTheSecondNothingOlder() throws {
        let plan = try Plan()
        defer { plan.remove() }
        plan.clock.pass(30 * 3600)
        var owner = try plan.writer(Actor.app)
        try owner.setHold("T4", "recent")
        plan.clock.pass(60)
        // The items were made 30 hours ago: past the first look's day
        #expect(plan.look("fable").map(\.id) == ["T4"])
        plan.clock.pass(60)
        #expect(plan.look("fable").isEmpty)
    }

    @Test func bodyEditsAreLeftOutUnlessAllAreAsked() throws {
        let plan = try Plan()
        defer { plan.remove() }
        _ = plan.look("fable")
        _ = plan.look("other")
        plan.clock.pass(60)
        var owner = try plan.writer(Actor.app)
        var edit = ItemEdit()
        edit.bodyAddition = "a note"
        try owner.edit("T4", edit)
        plan.clock.pass(60)
        #expect(plan.look("fable").isEmpty)
        #expect(plan.look("other", all: true).map(\.text) == ["body edited"])
    }

    @Test func eachAgentAndPlanKeepsItsOwnCursor() throws {
        let plan = try Plan()
        defer { plan.remove() }
        let odd = "a/b c"
        _ = plan.look(odd)
        #expect(plan.config.cursor(odd, at: plan.dir) != nil)
        #expect(plan.config.cursor("a", at: plan.dir) == nil)
        #expect(plan.config.cursor(odd, at: plan.root) == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: plan.config.dir.appendingPathComponent("changes").path)
        #expect(files.count == 1 && files[0].hasPrefix("agent-"))
    }

    @Test func sinceTakesADurationOrATime() {
        let now = ISO8601DateFormatter().date(from: "2026-11-10T12:00:00Z")!
        #expect(Changes.since("2h", now: now) == "2026-11-10T10:00:00Z")
        #expect(Changes.since("2026-11-05") == "2026-11-05")
        #expect(Changes.since("2026-11-05T13:00Z") == "2026-11-05T13:00Z")
        #expect(Changes.since("yesterday") == nil)
        #expect(Changes.since("2x") == nil)
    }

    @Test func theBriefOpensWithTheChangesTheOwnersFirst() {
        let row = { (actor: String, id: String, time: String) in
            ChangeRow(time: time, actor: actor, op: "set_hold", id: id, changes: [], text: "hold removed")
        }
        let store = Store(items: [Item(id: "T", title: "Test", kind: .project, project: "T", rank: 10)])
        let rows = [row("builder", "T2", "2026-11-10T12:05:00Z"), row(Actor.app, "T1", "2026-11-10T12:00:00Z")]
        let text = Prime.brief(store, name: "fable", changes: (rows, "2026-11-10T11:00:00Z")).split(separator: "\n").map(String.init)
        #expect(text[1] == "Since you last looked (2, the owner's first, starred):")
        #expect(text[2].contains("* 11-10 12:00 owner T1 hold removed"))
        #expect(text[3].contains("11-10 12:05 builder T2"))
        #expect(!Prime.brief(store, name: "fable", changes: ([], "x")).contains("Since you last looked"))
        let many = (0..<14).map { row("builder", "T\($0)", "2026-11-10T12:00:00Z") }
        #expect(Prime.brief(store, name: "fable", changes: (many, "2026-11-10T11:00:00Z"))
            .contains("(4 more: bocka changes --as fable --since 2026-11-10T11:00:00Z)"))
    }

    @Test func aClaimLogsWhereItWasMadeAndTheItemNeverCarriesIt() throws {
        let plan = try Plan()
        defer { plan.remove() }
        var builder = try plan.writer("builder")
        try builder.claim("T1", as: "builder", place: ClaimPlace(pane: "builder", machine: "m1"))
        #expect(try String(contentsOf: plan.dir.appendingPathComponent("items/T/T1.md"), encoding: .utf8).contains("claim_pane") == false)
        var places = ClaimPlace.read(ChangeLog.read(plan.dir))
        #expect(places["T1"]?.claimant == "builder" && places["T1"]?.place == ClaimPlace(pane: "builder", machine: "m1"))
        // A renewal from another machine moves it; one with no place keeps it
        plan.clock.pass(1)
        try builder.claim("T1", as: "builder", place: ClaimPlace(pane: "builder", machine: "m2"))
        plan.clock.pass(1)
        try builder.claim("T1", as: "builder")
        places = ClaimPlace.read(ChangeLog.read(plan.dir))
        #expect(places["T1"]?.place == ClaimPlace(pane: "builder", machine: "m2"))
        // A renewal logged from a pane of another name (a line from before the CLI kept the rule) moves nothing
        plan.clock.pass(1)
        try builder.claim("T1", as: "builder", place: ClaimPlace(pane: "fable", machine: "m1"))
        places = ClaimPlace.read(ChangeLog.read(plan.dir))
        #expect(places["T1"]?.place == ClaimPlace(pane: "builder", machine: "m2"))
        // A new claim with no place has none
        plan.clock.pass(1)
        try builder.release("T1")
        var other = try plan.writer("other")
        plan.clock.pass(1)
        try other.claim("T1", as: "other")
        places = ClaimPlace.read(ChangeLog.read(plan.dir))
        #expect(places["T1"]?.claimant == "other" && places["T1"]?.place == nil)
        #expect(throws: MutationError.self) { try other.claim("T2", as: "other", place: ClaimPlace(pane: "two\nlines", machine: "m1")) }
        // The coordinator claiming for another worker from its own pane: no place for that claim
        var fable = try plan.writer("fable")
        plan.clock.pass(1)
        try fable.claim("T2", as: "helper", place: ClaimPlace(pane: "fable", machine: "m1"))
        places = ClaimPlace.read(ChangeLog.read(plan.dir))
        #expect(places["T2"]?.claimant == "helper" && places["T2"]?.place == nil)
        // The store still loads and checks
        #expect(try Store.load(plan.dir).check().errors.isEmpty)
    }

    @Test func aBatchOnlyTellsTheCoordinatorOfItsOwnPlan() throws {
        final class Recorder: PushTransport {
            var sent: [PushMessage] = []
            func send(_ messages: [PushMessage]) { sent += messages }
        }
        let first = try Plan(), next = try Plan()
        defer { first.remove(); next.remove() }
        let recorder = Recorder()
        let batch = ChangeBatch(config: first.config, transport: recorder) { _ in nil }
        batch.delay = 60
        batch.machine = { "here" }
        batch.coordinator = { $0 == first.dir ? "first" : "next" }
        var agent = try first.writer("worker")
        try agent.setHold("T4", "later")
        batch.gather(agent.takeWritten(), plan: first.dir)
        #expect(batch.pending.isEmpty)
        var owner = try first.writer(Actor.app)
        for id in ["T1", "T2"] {
            try owner.setHold(id, "wait")
            batch.gather(owner.takeWritten(), plan: first.dir)
        }
        #expect(batch.pending.count == 2 && recorder.sent.isEmpty)
        var other = try next.writer(Actor.app)
        try other.setHold("T1", "stop")
        batch.gather(other.takeWritten(), plan: next.dir)
        #expect(recorder.sent.map(\.pane) == ["first", "first"])
        #expect(batch.pending.count == 1)
        batch.flush(waiting: true)
        batch.flush()
        #expect(recorder.sent.map(\.pane) == ["first", "first", "next"])
        #expect(batch.pending.isEmpty)
    }

    @Test func theOwnersChangeGoesToTheHolderOnThisMachineElseTheCoordinator() throws {
        let plan = try Plan()
        defer { plan.remove() }
        var builder = try plan.writer("builder")
        try builder.claim("T1", as: "builder", place: ClaimPlace(pane: "builder", machine: "here"))
        var away = try plan.writer("away")
        try away.claim("T2", as: "away", place: ClaimPlace(pane: "away", machine: "laptop"))
        // Claimed by the coordinator for helper from the coordinator's pane: that is not helper's pane
        var fable = try plan.writer("fable")
        try fable.claim("T3", as: "helper", place: ClaimPlace(pane: "fable", machine: "here"))
        var owner = try plan.writer(Actor.app)
        _ = owner.takeWritten()
        try owner.setHold("T1", "wait")
        try owner.setHold("T2", "wait")
        try owner.setHold("T4", "wait")
        try owner.setHold("T3", "wait")
        try owner.release("T1")
        var edit = ItemEdit()
        edit.bodyAddition = "only a note"
        try owner.edit("T4", edit)
        let written = owner.takeWritten()
        #expect(written.count == 6 && owner.takeWritten().isEmpty)
        let store = try Store.load(plan.dir)
        let log = ChangeLog.read(plan.dir)
        let sent = Push.messages(written, log: log, store: store, machine: "here", coordinator: "fable")
        #expect(sent.map(\.pane) == ["builder", "builder", "fable", "fable", "fable"], "\(sent)")
        #expect(sent[0].text == "the owner changed T1 in Bocka: held: wait (bocka show T1)")
        #expect(sent[1].text.contains("T1 in Bocka: released (was builder)"))
        #expect(sent[2].text.contains("T2") && sent[3].text.contains("T4") && sent[4].text.contains("T3"))
        // Asked of the plan's log for these changes alone, the same lines go to the same panes
        #expect(Push.messages(written, plan: plan.dir, store: store, machine: "here", coordinator: "fable") == sent)
        #expect(ClaimPlace.lines(in: plan.dir, of: ["T1"]).allSatisfy { ClaimPlace.starts.contains($0.op) })
        // Nobody to tell: nothing
        let unclaimed = written.filter { $0.ids == ["T4"] }
        #expect(Push.messages(unclaimed, log: log, store: store, machine: "here", coordinator: nil).isEmpty)
        // Only the owner's changes are pushed
        #expect(Push.messages(builder.takeWritten(), log: log, store: store, machine: "here", coordinator: "fable").isEmpty)
    }

    @Test func aLongRunOfChangesIsCutPerPane() throws {
        let plan = try Plan()
        defer { plan.remove() }
        var owner = try plan.writer(Actor.app)
        for round in 0..<6 {
            for id in ["T1", "T2"] { try owner.setHold(id, round % 2 == 0 ? "wait \(round)" : nil) }
        }
        let sent = Push.messages(owner.takeWritten(), log: [], store: try Store.load(plan.dir), machine: "here", coordinator: "fable")
        #expect(sent.count == Push.perPane + 1)
        #expect(sent.last?.text == "the owner made 4 more changes in Bocka: bocka changes")
    }

    @Test func dojoSendHandsEachLineToDojosCommandAndNeverSpeaksForAPane() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-dojo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let record = root.appendingPathComponent("record")
        let stub = root.appendingPathComponent("dojo")
        try Data("""
        #!/bin/sh
        printf '%s|%s|%s|token=%s\\n' "$1" "$2" "$3" "${DOJO_TOKEN:-none}" >> "\(record.path)"
        cat >> "\(record.path)"
        """.utf8).write(to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        let send = DojoSend(executable: stub, environment: ["DOJO_TOKEN": "a-pane-token", "DOJO_PANE": "builder", "PATH": "/usr/bin:/bin"])
        send.send([PushMessage(pane: "fable", text: "one"), PushMessage(pane: "claude-1", text: "two")])
        send.drain()
        let got = try String(contentsOf: record, encoding: .utf8)
        #expect(got == "send|fable|-|token=none\none\nsend|claude-1|-|token=none\ntwo\n", "\(got)")
    }

    @Test func withoutDojoNothingHappensAndNothingFails() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-nodojo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let message = PushMessage(pane: "fable", text: "one")
        #expect(!DojoSend(executable: root.appendingPathComponent("missing")).deliver(message))
        // Today's dojo outside a pane: refuses at once
        let refuses = root.appendingPathComponent("refuses")
        try Data("#!/bin/sh\necho 'dojo: not inside Xyntetik Dojo: DOJO_TOKEN is not set' >&2\nexit 1\n".utf8).write(to: refuses)
        // One that never reads its input and hangs
        let hangs = root.appendingPathComponent("hangs")
        try Data("#!/bin/sh\nexec sleep 30\n".utf8).write(to: hangs)
        for file in [refuses, hangs] { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path) }
        #expect(!DojoSend(executable: refuses).deliver(message))
        let started = Date()
        #expect(!DojoSend(executable: hangs, timeout: 0.5).deliver(message))
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(DojoSend.standard(environment: ["BOCKA_DOJO": refuses.path]).executable == refuses)
    }

    @Test func theCoordinatorAndTheMachineAreKeptOnThisMachine() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-coord-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let config = BockaConfig(dir: root)
        let a = root.appendingPathComponent("a"), b = root.appendingPathComponent("b")
        #expect(config.coordinator(at: a) == nil)
        try config.setCoordinator("fable", at: a)
        try config.setCoordinator("leader", at: b)
        try config.setCoordinator("fable-2", at: a)
        #expect(config.coordinator(at: a) == "fable-2" && config.coordinator(at: b) == "leader")
        try config.setCoordinator(nil, at: a)
        #expect(config.coordinator(at: a) == nil && config.coordinator(at: b) == "leader")
        let machine = try #require(config.machine)
        #expect(machine.count == 12 && config.machine == machine)
    }

    @Test func theRelayTakesChangesAndNothingWithIt() throws {
        #expect(try RelayPolicy.request(["changes"]) == .changes)
        #expect(throws: MutationError.self) { try RelayPolicy.request(["changes", "--since", "2h"]) }
    }
}
