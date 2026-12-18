#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import BockaCore

/// A window on a copy writes by asking the plan's host: each operation of the mutation layer goes
/// out as a request, the host does it, and the copy is brought up to the host before it returns.
@Suite struct PlanRequestTests {
    /// Only this short-lived child opens the script for writing. A concurrent login cannot
    /// inherit a writer and keep Linux from executing another test's stand-in.
    private func writeStandIn(_ text: String, to url: URL) throws {
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: "/bin/sh")
        writer.arguments = ["-c", #"umask 077; printf '%s' "$1" > "$2""#, "fixture", text, url.path]
        writer.environment = ["PATH": "/usr/bin:/bin"]
        try writer.run()
        writer.waitUntilExit()
        try #require(writer.terminationStatus == 0)
    }

    /// The host, played in this process: a request goes through JSON both ways, as over the wire, a
    /// Mutator on the host's folder does it as the owner, and the copy is filled from that folder.
    private final class Loopback: PlanRequestSender, @unchecked Sendable {
        let plan: URL
        let copy: PlanCopy
        let locks: URL
        var sent: [PlanRequest] = []
        var away = false

        init(plan: URL, copy: PlanCopy, locks: URL) {
            self.plan = plan
            self.copy = copy
            self.locks = locks
        }

        func send(_ request: PlanRequest, based: [String: String]) throws -> ChangeSet {
            if away { throw StoreError("cannot reach the plan's host host.example.org") }
            sent.append(request)
            let wire = try JSONDecoder().decode(PlanRequest.self, from: JSONEncoder().encode(request))
            var host = try Mutator(dir: plan, actor: Actor.app, lockDirectory: locks)
            defer { _ = try? copy.fill(from: PlanSnapshot(dir: plan, lockDirectory: locks), address: "ssh://host.example.org/plan", now: "2026-01-01T00:00:00Z") }
            let set = try host.apply(wire, based: based)
            return try JSONDecoder().decode(ChangeSet.self, from: JSONEncoder().encode(set))
        }
    }

    /// A plan on its host, a filled copy of it, and the window's Mutator on the copy.
    private final class Fixture {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-request-\(UUID().uuidString)")
        var plan: URL { base.appendingPathComponent("plan") }
        var locks: URL { base.appendingPathComponent("locks") }
        let copy: PlanCopy
        let host: Loopback
        var window: Mutator

        init() throws {
            let plan = base.appendingPathComponent("plan"), locks = base.appendingPathComponent("locks")
            try StoreFolder.create(at: plan, name: "Hosted")
            var first = try Mutator(dir: plan, actor: "tester", lockDirectory: locks)
            try first.createProject("T", title: "Test")
            _ = try first.create(parent: "T", title: "One")
            _ = try first.create(parent: "T", title: "Two")
            _ = try first.create(parent: "T1", title: "Under one")
            copy = PlanCopy(dir: base.appendingPathComponent("copy"))
            try copy.fill(from: PlanSnapshot(dir: plan, lockDirectory: locks), address: "ssh://host.example.org/plan", now: "2026-01-01T00:00:00Z")
            host = Loopback(plan: plan, copy: copy, locks: locks)
            window = try Mutator(dir: copy.dir, actor: Actor.app, lockDirectory: base.appendingPathComponent("window-locks"))
            window.host = host
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        /// The item as the host's folder has it.
        func onHost(_ id: String) throws -> Item? { try Store.load(plan).item(id) }
    }

    @Test func aWindowsOperationsAreDoneByTheHostAndReadBackFromTheCopy() throws {
        let f = try Fixture()
        let made = try f.window.create(parent: "T", title: "Made in the window", size: "S")
        #expect(made.createdID == "T3")
        #expect(try f.onHost("T3")?.title == "Made in the window")
        #expect(f.window.store.item("T3")?.size == "S")

        _ = try f.window.edit("T3", ItemEdit(title: "Renamed", size: .some(nil), bodyAddition: "A paragraph."))
        #expect(try f.onHost("T3")?.title == "Renamed")
        #expect(try f.onHost("T3")?.size == nil)
        #expect(f.window.store.item("T3")?.body.contains("A paragraph.") == true)

        _ = try f.window.setHold("T1", "waits for the answer", until: "2027-01-01")
        #expect(try f.onHost("T1")?.hold == "waits for the answer" && f.window.store.item("T1")?.holdUntil == "2027-01-01")
        _ = try f.window.setHold("T1", nil)

        _ = try f.window.setOwnerDecision("T2", "Which way?", options: [OwnerOption("Left", why: "shorter"), OwnerOption("Right")])
        #expect(try f.onHost("T2")?.ownerDecision == "Which way?")
        _ = try f.window.answerDecision("T2", "Left")
        #expect(try f.onHost("T2")?.ownerDecision == nil)
        #expect(f.window.store.item("T2")?.body.contains("Left") == true)

        _ = try f.window.setOwnerAction("T2", "Sign it")
        _ = try f.window.confirmAction("T2")
        #expect(try f.onHost("T2")?.ownerAction == nil)

        _ = try f.window.setReviewed("T3", true)
        _ = try f.window.setPriority("T3", .first)
        #expect(try f.onHost("T3")?.priority != nil && f.window.store.item("T3")?.reviewed == true)
        _ = try f.window.link("T3", .blockedBy, "T2")
        #expect(try f.onHost("T3")?.blockedBy == ["T2"])
        _ = try f.window.unlink("T3", .blockedBy, "T2")
        _ = try f.window.reorder("T3", .before("T1"))
        _ = try f.window.move("T1.1", parent: "T2")
        #expect(try f.onHost("T1.1")?.parent == "T2" && f.window.store.item("T1.1")?.parent == "T2")
        _ = try f.window.claim("T3", as: "laptop", ttl: "2h", place: ClaimPlace(pane: "laptop", machine: "m1"))
        #expect(try f.onHost("T3")?.claimedBy == "laptop")
        _ = try f.window.release("T3")
        _ = try f.window.setStatus("T3", .done, note: "the owner's word")
        #expect(try f.onHost("T3")?.status == .done)
        _ = try f.window.createProject("W", title: "Website")
        #expect(f.window.store.projects.map(\.id) == ["T", "W"])

        // every one of them was a request, and this side wrote no file of its own
        #expect(f.host.sent.count == 18)
        #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("window-locks").path))
        #expect(try Store.load(f.plan).check().errors.isEmpty)
        // the change log on the host names the owner, as for a window on the host itself
        let actors = Set(ChangeLog.read(f.plan).map(\.actor))
        #expect(actors == ["tester", Actor.app])
    }

    @Test func undoAndRedoGoToTheHostWithTheChangeSetItAnswered() throws {
        let f = try Fixture()
        var history = EditHistory()
        history.record(try f.window.edit("T1", ItemEdit(title: "Changed")))
        #expect(try f.onHost("T1")?.title == "Changed")
        try history.undo(with: &f.window)
        #expect(try f.onHost("T1")?.title == "One" && f.window.store.item("T1")?.title == "One")
        try history.redo(with: &f.window)
        #expect(try f.onHost("T1")?.title == "Changed" && f.window.store.item("T1")?.title == "Changed")
        #expect(f.host.sent.suffix(2).map { if case .undo = $0 { return "undo" } else if case .redo = $0 { return "redo" } else { return "" } } == ["undo", "redo"])
    }

    @Test func theHostsRefusalComesBackWordForWordAndNothingChanges() throws {
        let f = try Fixture()
        var local = try Mutator(dir: f.plan, actor: Actor.app, lockDirectory: f.locks)
        var said: String?
        do { _ = try local.answerDecision("T1", "Yes") } catch { said = "\(error)" }
        let before = try Store.load(f.plan).item("T1")
        #expect(throws: MutationError.self) { _ = try f.window.answerDecision("T1", "Yes") }
        do { _ = try f.window.answerDecision("T1", "Yes") } catch { #expect("\(error)" == said) }
        #expect(try Store.load(f.plan).item("T1") == before)
        #expect(f.window.store.item("T1") == before)
    }

    /// The copy is as old as its last fill. An agent writes the item on the host; the window, not yet
    /// filled again, sends an edit composed against what it shows. Done as asked, the edit would put
    /// the window's text over the agent's.
    @Test func anEditComposedAgainstAnItemThatChangedOnTheHostIsRefused() throws {
        let f = try Fixture()
        var agent = try Mutator(dir: f.plan, actor: "an-agent", lockDirectory: f.locks)
        _ = try agent.edit("T1", ItemEdit(bodyAddition: "The agent's finding."))
        #expect(f.window.store.item("T1")?.body.contains("finding") == false)   // the window has not seen it
        do {
            _ = try f.window.edit("T1", ItemEdit(body: "The owner's text, written over what the window showed.\n"))
            Issue.record("the host took an edit composed against an older file")
        } catch {
            #expect("\(error)" == "T1 was changed on the plan's host after this window read it. Nothing was changed. The window now shows it as it is: look again.")
        }
        #expect(try f.onHost("T1")?.body.contains("The agent's finding.") == true)
        #expect(try f.onHost("T1")?.body.contains("owner's text") == false)
        // the window shows the host's version now, and the same edit, made against it, goes through
        #expect(f.window.store.item("T1")?.body.contains("The agent's finding.") == true)
        _ = try f.window.edit("T1", ItemEdit(bodyAddition: "The owner's answer to it."))
        #expect(try f.onHost("T1")?.body.contains("The owner's answer to it.") == true)
        // an answer to a question that was reworded meanwhile is refused the same way
        _ = try agent.setOwnerDecision("T2", "Left or right?", options: [OwnerOption("Left"), OwnerOption("Right")])
        _ = try f.host.copy.fill(from: PlanSnapshot(dir: f.plan, lockDirectory: f.locks), address: "ssh://host.example.org/plan", now: "t")
        try f.window.reload()
        _ = try agent.setOwnerDecision("T2", "Up or down?", options: [OwnerOption("Up"), OwnerOption("Down")])
        #expect(throws: MutationError.self) { _ = try f.window.answerDecision("T2", "Left") }
        #expect(try f.onHost("T2")?.ownerDecision == "Up or down?")
        // another item, untouched on the host, is not held up by any of it
        _ = try f.window.setHold("T1.1", "fine")
        #expect(try f.onHost("T1.1")?.hold == "fine")
    }

    /// One Mutator on the host for a whole connection: what it loaded when the connection began says
    /// nothing about the plan now. Each request is held against the files as they are, under the lock.
    @Test func aHostMutatorThatLivesAcrossRequestsJudgesEachByThePlanAsItIs() throws {
        let f = try Fixture()
        var host = try Mutator(dir: f.plan, actor: Actor.app, lockDirectory: f.locks)   // loaded once, here
        func now(_ path: String) throws -> String { sha256Hex([UInt8](try Data(contentsOf: f.plan.appendingPathComponent(path)))) }
        let refusal = " was changed on the plan's host after this window read it. Nothing was changed. The window now shows it as it is: look again."

        // an agent writes T2 after this Mutator loaded the plan; a window filled since composes against T2 as it is
        var agent = try Mutator(dir: f.plan, actor: "an-agent", lockDirectory: f.locks)
        _ = try agent.edit("T2", ItemEdit(bodyAddition: "The agent's finding."))
        _ = try host.apply(.edit(id: "T2", edit: ItemEdit(bodyAddition: "The owner's answer.")), based: ["items/T/T2.md": try now("items/T/T2.md")])
        let body = try #require(try f.onHost("T2")?.body)
        #expect(body.contains("The agent's finding.") && body.contains("The owner's answer."))

        // between two requests of the connection the agent writes T1; a request composed against T1 as it was is refused in these words
        let before = try now("items/T/T1.md")
        _ = try agent.edit("T1", ItemEdit(bodyAddition: "A second finding."))
        do {
            _ = try host.apply(.edit(id: "T1", edit: ItemEdit(body: "Over it.\n")), based: ["items/T/T1.md": before])
            Issue.record("taken though T1 changed between the requests")
        } catch {
            #expect("\(error)" == "T1" + refusal)
        }
        #expect(try f.onHost("T1")?.body.contains("A second finding.") == true)
        // a file the request rests on that is gone is a change too
        try FileManager.default.removeItem(at: f.plan.appendingPathComponent("items/T/T1.1.md"))
        do {
            _ = try host.apply(.setHold(id: "T1.1", reason: "x", until: nil), based: ["items/T/T1.1.md": "0000"])
            Issue.record("taken though the file is gone")
        } catch {
            #expect("\(error)" == "T1.1" + refusal)
        }
    }

    /// The comparison and the write are under one lock: a writer that holds the lock keeps the request
    /// waiting, and the request sees what that writer wrote.
    @Test func theComparisonIsMadeUnderTheWriteLock() throws {
        let f = try Fixture()
        var host = try Mutator(dir: f.plan, actor: Actor.app, lockDirectory: f.locks)
        let based = ["items/T/T1.md": sha256Hex([UInt8](try Data(contentsOf: f.plan.appendingPathComponent("items/T/T1.md"))))]
        var held: StoreWriteLock? = try StoreWriteLock(dir: f.plan, lockDirectory: f.locks)
        #expect(held != nil)
        // while another writer holds the lock the request cannot even compare: it waits, and here gives up
        do {
            _ = try host.apply(.setHold(id: "T1", reason: "while locked", until: nil), based: based)
            Issue.record("the request did not wait for the lock")
        } catch {
            #expect("\(error)".contains("another process is writing this plan"))
        }
        #expect(try f.onHost("T1")?.hold == nil)
        held = nil
        _ = try host.apply(.setHold(id: "T1", reason: "after the lock", until: nil), based: based)
        #expect(try f.onHost("T1")?.hold == "after the lock")
    }

    @Test func withTheHostAwayAnOperationFailsAndTheCopyStaysAsItWas() throws {
        let f = try Fixture()
        f.host.away = true
        #expect(throws: StoreError.self) { _ = try f.window.edit("T1", ItemEdit(title: "Not sent")) }
        #expect(f.window.store.item("T1")?.title == "One")
        #expect(try f.onHost("T1")?.title == "One")
    }

    @Test func aCopyWithNothingToSendThroughRefusesEveryWrite() throws {
        let f = try Fixture()
        var alone = try Mutator(dir: f.copy.dir, actor: Actor.app, lockDirectory: f.base.appendingPathComponent("window-locks"))
        #expect(throws: MutationError.self) { _ = try alone.edit("T1", ItemEdit(title: "Into the copy")) }
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "One")
    }

    @Test func aChangeSetFromAnotherMachineWritesOnlyFilesOfThePlan() throws {
        let f = try Fixture()
        var host = try Mutator(dir: f.plan, actor: Actor.app, lockDirectory: f.locks)
        let outside = ChangeSet(summary: "x", changes: [FileChange(path: "../escaped.md", before: Array("a".utf8), after: nil)])
        #expect(throws: MutationError.self) { _ = try host.apply(.undo(outside)) }
        #expect(throws: MutationError.self) { _ = try host.apply(.redo(ChangeSet(summary: "x", changes: [FileChange(path: "READONLY", before: nil, after: Array("a".utf8))]))) }
        #expect(!FileManager.default.fileExists(atPath: f.base.appendingPathComponent("escaped.md").path))
        #expect(!(try Store.load(f.plan).isReadOnly))
    }

    /// A window drops its session on its own thread: when the plan is closed, when another plan is
    /// opened in its place. With a host that has gone silent the login does not end when asked, and
    /// the one who drops the session must not wait for it: not for the login's limit, not at all.
    @Test func droppingASessionNeverHoldsItsCaller() throws {
        let f = try Fixture()
        // a stand-in for ssh that says who it is, answers one request, and then stays whatever happens to its input
        let script = f.base.appendingPathComponent("ssh-that-goes-silent")
        let pidFile = f.base.appendingPathComponent("ssh-pid")
        try writeStandIn("""
        #!/bin/sh
        echo $$ > '\(pidFile.path)'
        read line
        echo '{"protocol":1,"out":"","err":"","token":"t1"}'
        exec sleep 60 < /dev/null

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let plan = try RemotePlan("ssh://tester@host.example.org" + f.plan.path)
        var session: RemoteSession? = RemoteSession(plan: plan, copy: f.copy,
                                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 5)
        try session?.startLoginForTesting()
        let pid = try #require(Int32(try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == 0, "the stand-in login is not up")

        // dropped here, as a window drops it
        let began = Date()
        session = nil
        let held = Date().timeIntervalSince(began)
        #expect(held < 0.1, "dropping the session held its caller for \(held) s")

        // and the login is ended all the same, behind the caller's back, within its limit
        var gone = false
        for _ in 0..<200 where !gone {
            usleep(50_000)
            gone = kill(pid, 0) != 0
        }
        #expect(gone, "the login was left running")
    }

    /// A connection is closed from wherever its owner is: a window's queue, or wherever the last
    /// reference goes. That is rarely the thread that started the login, and the close must come back
    /// all the same: also from a login that does not end when its input is closed.
    @Test func aConnectionClosesFromAnotherThreadAndFromALoginThatDoesNotEnd() throws {
        let f = try Fixture()
        // a stand-in for ssh that answers one request and then ignores that its input closed
        let script = f.base.appendingPathComponent("ssh-that-stays")
        try writeStandIn("""
        #!/bin/sh
        read line
        echo '{"protocol":1,"out":"","err":"","token":"t1"}'
        exec sleep 60 < /dev/null

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let plan = try RemotePlan("ssh://tester@host.example.org" + f.plan.path)
        let connection = HostConnection(plan: plan, environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"])
        connection.closeLimit = 0.5
        // started on one thread
        let started = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var token: String?
        Thread.detachNewThread {
            token = try? connection.token()
            started.signal()
        }
        #expect(started.wait(timeout: .now() + 10) == .success)
        #expect(token == "t1")
        // closed on another, and back well inside the time the login would have stayed
        let began = Date()
        let closed = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            connection.close()
            closed.signal()
        }
        #expect(closed.wait(timeout: .now() + 20) == .success, "the close did not come back")
        #expect(Date().timeIntervalSince(began) < 10)
        // and the next call starts a new login, as after any close
        #expect((try? connection.token()) == "t1")
        connection.close()
    }

    /// The whole road with real processes: the window's Mutator, the writer, one held-open connection
    /// through a stand-in for ssh, and `bocka remote` on the host's folder with a config of its own.
    @Test func throughOneOpenConnectionToBockaRemote() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin")
        let calls = f.base.appendingPathComponent("ssh-calls")
        try writeStandIn("""
        #!/bin/sh
        echo login >> '\(calls.path)'
        exec env -i PATH=/usr/bin:/bin HOME='\(f.base.path)' BOCKA_CONFIG_DIR='\(f.base.path)/host-config' BOCKA_LOCK_DIR='\(f.locks.path)' BOCKA_CACHE_DIR='\(f.base.path)/host-cache' '\(binary.path)' remote

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let plan = try RemotePlan("ssh://tester@host.example.org" + f.plan.path)
        let connection = HostConnection(plan: plan, environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"])
        defer { connection.close() }
        f.window.host = RemoteWriter(connection: connection, copy: f.copy, now: { "2026-01-02T00:00:00Z" })

        let made = try f.window.create(parent: "T", title: "Over the wire")
        #expect(made.createdID == "T3")
        #expect(try f.onHost("T3")?.title == "Over the wire" && f.window.store.item("T3")?.title == "Over the wire")
        _ = try f.window.setOwnerDecision("T3", "Which?", options: [OwnerOption("This"), OwnerOption("That")])
        _ = try f.window.answerDecision("T3", "This")
        #expect(try f.onHost("T3")?.body.contains("This") == true)
        // the host's refusal, as the host words it
        var local = try Mutator(dir: f.plan, actor: Actor.app, lockDirectory: f.locks)
        var said: String?
        do { _ = try local.answerDecision("T1", "Yes") } catch { said = "\(error)" }
        do {
            _ = try f.window.answerDecision("T1", "Yes")
            Issue.record("the host did not refuse")
        } catch {
            #expect("\(error)" == said)
        }
        // the copy was filled by the same connection: one login for all of it
        #expect(f.copy.state?.filled == "2026-01-02T00:00:00Z")
        #expect(try String(contentsOf: calls, encoding: .utf8) == "login\n")
        #expect(ChangeLog.read(f.plan).contains { $0.actor == Actor.app })
    }

    /// A window's session: it asks whether anything changed, fills when it did, and knows when the host is away.
    @Test func aSessionFillsWhenTheHostChangedAndSaysWhenItIsAway() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin"), down = f.base.appendingPathComponent("down")
        try writeStandIn("""
        #!/bin/sh
        test -e '\(down.path)' && { echo 'ssh: connect to host host.example.org: no route' >&2; exit 255; }
        exec env -i PATH=/usr/bin:/bin HOME='\(f.base.path)' BOCKA_CONFIG_DIR='\(f.base.path)/host-config' BOCKA_LOCK_DIR='\(f.locks.path)' BOCKA_CACHE_DIR='\(f.base.path)/host-cache' '\(binary.path)' remote

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let session = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: f.copy,
                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 5, now: { "2026-01-03T00:00:00Z" })
        func poll() -> RemoteSession.Outcome {
            let done = DispatchSemaphore(value: 0)
            let box = OutcomeBox()
            session.poll { box.value = $0; done.signal() }
            done.wait()
            return box.value
        }
        try session.fill()
        #expect(poll() == .same)
        #expect(session.away == nil && session.awayLine == nil)
        // a change on the host, by anyone
        var host = try Mutator(dir: f.plan, actor: "an-agent", lockDirectory: f.locks)
        _ = try host.edit("T1", ItemEdit(title: "Changed by an agent"))
        #expect(poll() == .filled)
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "Changed by an agent")
        #expect(poll() == .same)
        // the window's own write goes over the same connection
        f.window.host = session
        _ = try f.window.setHold("T2", "from the window")
        #expect(try f.onHost("T2")?.hold == "from the window" && f.window.store.item("T2")?.hold == "from the window")
        // the host goes away: said once asked, the copy stays, a write fails and changes nothing
        try Data().write(to: down)
        _ = try host.edit("T1", ItemEdit(title: "While the window could not see"))
        session.closeForTesting()
        if case .away(let why) = poll() { #expect(why.contains("cannot reach the plan's host")) } else { Issue.record("not away") }
        #expect(session.awayLine == "Copy from 2026-01-03T00:00:00Z: host.example.org cannot be reached. Nothing can be changed until it answers.")
        #expect(throws: StoreError.self) { _ = try f.window.setHold("T2", nil) }
        #expect(f.window.store.item("T2")?.hold == "from the window")
        // and comes back: the next ask fills
        try FileManager.default.removeItem(at: down)
        #expect(poll() == .filled)
        #expect(session.away == nil)
        #expect(try Store.load(f.copy.dir).item("T1")?.title == "While the window could not see")
        // a refusal is an answer: the host is not away for it
        #expect(throws: MutationError.self) { _ = try f.window.answerDecision("T1", "Yes") }
        #expect(session.away == nil)
    }

    /// The line that says the host is away names the time the host last answered for the copy, not the
    /// time something was last fetched. The window asks every few seconds whether anything changed; each
    /// answer of "nothing" says the copy is as the host has it at that moment. The line named the last
    /// fetch, so a plan nobody had changed since the morning read as a copy from the morning though the
    /// host had answered for it a moment ago. The time is kept with the copy too, at most once a minute
    /// and when the host goes away, so that a window opened later with the host still away says it too.
    @Test func theAwayLineNamesWhenTheHostLastAnsweredForTheCopy() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin"), down = f.base.appendingPathComponent("down")
        try writeStandIn("""
        #!/bin/sh
        test -e '\(down.path)' && { echo 'ssh: connect to host host.example.org: no route' >&2; exit 255; }
        exec env -i PATH=/usr/bin:/bin HOME='\(f.base.path)' BOCKA_CONFIG_DIR='\(f.base.path)/host-config' BOCKA_LOCK_DIR='\(f.locks.path)' BOCKA_CACHE_DIR='\(f.base.path)/host-cache' '\(binary.path)' remote

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let clock = Clock("2026-01-03T08:00:00Z")
        let plan = try RemotePlan("ssh://tester@host.example.org" + f.plan.path)
        let environment = ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"]
        let session = RemoteSession(plan: plan, copy: f.copy, environment: environment, timeout: 5, now: { clock.value })
        func poll(_ session: RemoteSession) -> RemoteSession.Outcome {
            let done = DispatchSemaphore(value: 0)
            let box = OutcomeBox()
            session.poll { box.value = $0; done.signal() }
            done.wait()
            return box.value
        }
        try session.fill()
        #expect(f.copy.state?.filled == "2026-01-03T08:00:00Z")
        // the afternoon: nothing changed on the host, and it says so twice within one minute
        clock.value = "2026-01-03T15:30:10Z"
        #expect(poll(session) == .same)
        clock.value = "2026-01-03T15:30:40Z"
        #expect(poll(session) == .same)
        // kept with the copy once in that minute; the fetch's own time stays what it was
        #expect(f.copy.state?.checked == "2026-01-03T15:30:10Z" && f.copy.state?.filled == "2026-01-03T08:00:00Z")
        // the host goes away
        try Data().write(to: down)
        session.closeForTesting()
        clock.value = "2026-01-03T15:31:00Z"
        if case .away = poll(session) {} else { Issue.record("not away") }
        #expect(session.awayLine == "Copy from 2026-01-03T15:30:40Z: host.example.org cannot be reached. Nothing can be changed until it answers.")
        // and the last answer is with the copy now, to the second
        #expect(f.copy.state?.checked == "2026-01-03T15:30:40Z")
        // another window, opened while the host is still away, says the same
        let later = RemoteSession(plan: plan, copy: f.copy, environment: environment, timeout: 5, now: { "2026-01-03T18:00:00Z" })
        if case .away = poll(later) {} else { Issue.record("the second window: not away") }
        #expect(later.awayLine == "Copy from 2026-01-03T15:30:40Z: host.example.org cannot be reached. Nothing can be changed until it answers.")
        // back, with a change: the fetch's time moves, and the copy is as the host has it from then
        try FileManager.default.removeItem(at: down)
        var host = try Mutator(dir: f.plan, actor: "an-agent", lockDirectory: f.locks)
        _ = try host.edit("T1", ItemEdit(title: "Changed in the evening"))
        #expect(poll(later) == .filled)
        #expect(f.copy.state?.filled == "2026-01-03T18:00:00Z" && f.copy.state?.asOf == "2026-01-03T18:00:00Z")
    }

    /// A clock a test moves.
    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var time: String
        init(_ time: String) { self.time = time }
        var value: String {
            get { lock.lock(); defer { lock.unlock() }; return time }
            set { lock.lock(); time = newValue; lock.unlock() }
        }
    }

    /// A window does not stand still while its change is on the way: the session asks the host on its
    /// own queue and lets the window's thread run what the window gave it until the answer is in.
    @Test func aWriteLetsTheWindowsThreadRunUntilTheHostHasAnswered() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin")
        try writeStandIn("""
        #!/bin/sh
        exec env -i PATH=/usr/bin:/bin HOME='\(f.base.path)' BOCKA_CONFIG_DIR='\(f.base.path)/host-config' BOCKA_LOCK_DIR='\(f.locks.path)' BOCKA_CACHE_DIR='\(f.base.path)/host-cache' '\(binary.path)' remote

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let session = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: f.copy,
                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 5)
        var turns = 0
        var answeredAtReturn = false
        session.whileWaiting = { answered in
            while !answered() {
                turns += 1
                usleep(1000)
            }
            answeredAtReturn = answered()
        }
        f.window.host = session
        _ = try f.window.setHold("T1", "sent while the window ran")
        #expect(turns > 0 && answeredAtReturn)
        #expect(try f.onHost("T1")?.hold == "sent while the window ran" && f.window.store.item("T1")?.hold == "sent while the window ran")
        // a refusal comes through the same way
        #expect(throws: MutationError.self) { _ = try f.window.answerDecision("T1", "Yes") }
        // the lines a window shows
        #expect(session.lineWhileSending(seconds: 0) == "Sending to host.example.org.")
        #expect(session.lineWhileSending(seconds: 7) == "Sending to host.example.org: no answer for 7 s. Given up on at 5 s.")
        #expect(session.lineWhileSending(seconds: 0, refused: true) == "Sending to host.example.org. Nothing else is taken until then: what you just did was not.")
        #expect(session.lineWhileSending(seconds: 7, refused: true).hasSuffix("Given up on at 5 s. Nothing else is taken until then: what you just did was not."))
        #expect(session.lineWhenWritingIsOff == "host.example.org cannot be reached: nothing can be changed until it answers.")
        #expect(session.lineWhileFetching(nil) == "Asking host.example.org for the plan.")
        #expect(session.lineWhileFetching(PlanCopy.Progress(files: 3, filesDone: 1, bytes: 3_000_000, bytesDone: 1_000_000))
                == "Fetching the plan from host.example.org: 1 of 3 files, 1 of 3 MB.")
    }

    /// Seen in a live window: the host fell silent while the regular question was out, a change was asked
    /// for behind it, and the window waited for the question's limit and then for its own. The limit of
    /// a change counts from when the window asked. And a change whose answer never came is not said to
    /// have failed: the host may have made it.
    @Test func aChangeBehindASilentQuestionIsGivenUpOnAtItsOwnLimitAndIsNotSaidToHaveFailed() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin"), silent = f.base.appendingPathComponent("silent")
        // A host whose answers stop while the file is there: the request still reaches it. One process, as
        // ssh is: when it is killed its end of the pipe closes.
        try writeStandIn("""
        #!/usr/bin/python3
        import os, subprocess, sys, time
        env = {"PATH": "/usr/bin:/bin", "HOME": "\(f.base.path)", "BOCKA_CONFIG_DIR": "\(f.base.path)/host-config", "BOCKA_LOCK_DIR": "\(f.locks.path)", "BOCKA_CACHE_DIR": "\(f.base.path)/host-cache"}
        host = subprocess.Popen(["\(binary.path)", "remote"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, env=env)
        while True:
            line = sys.stdin.buffer.readline()
            if not line:
                break
            host.stdin.write(line)
            host.stdin.flush()
            answer = host.stdout.readline()
            while os.path.exists("\(silent.path)"):
                time.sleep(0.05)
            sys.stdout.buffer.write(answer)
            sys.stdout.buffer.flush()

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let session = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: f.copy,
                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 2)
        try session.fill()
        session.whileWaiting = { answered in while !answered() { usleep(5000) } }
        f.window.host = session
        try Data().write(to: silent)
        session.poll { _ in }   // the regular question goes out and gets no answer
        usleep(100_000)
        let asked = Date()
        do {
            _ = try f.window.setHold("T1", "asked for while the host was silent")
            Issue.record("no answer came, yet the change returned")
        } catch {
            #expect("\(error)" == "host.example.org did not answer. The change may or may not have been made there: the window shows the plan as the host has it when it answers again.")
        }
        let waited = Date().timeIntervalSince(asked)
        #expect(waited >= 1.5 && waited < 3.5, "waited \(waited) s for a limit of 2")
        // Seen in a live window too: the timer went on asking while the change waited, its questions
        // stood on the queue, and "is the host away" was answered only after all of them. It is
        // answered at once, and questions do not pile up: asked five times with the host still silent,
        // one goes out.
        let before = Date()
        #expect(session.away != nil)
        let answers = Counter()
        for _ in 0..<5 { session.poll { _ in answers.add() } }
        #expect(session.away != nil)
        #expect(Date().timeIntervalSince(before) < 0.5)
        try FileManager.default.removeItem(at: silent)
        usleep(1_500_000)
        #expect(answers.count == 1)
        #expect(session.away == nil)
    }

    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var n = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return n }
        func add() { lock.lock(); n += 1; lock.unlock() }
    }

    /// Opening a plan fetches it off the window's thread and says how far it has come.
    @Test func bringingTheCopyUpReportsProgressAndTheEnd() throws {
        let f = try Fixture()
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        let script = f.base.appendingPathComponent("ssh-standin"), down = f.base.appendingPathComponent("down")
        try writeStandIn("""
        #!/bin/sh
        test -e '\(down.path)' && exit 255
        exec env -i PATH=/usr/bin:/bin HOME='\(f.base.path)' BOCKA_CONFIG_DIR='\(f.base.path)/host-config' BOCKA_LOCK_DIR='\(f.locks.path)' BOCKA_CACHE_DIR='\(f.base.path)/host-cache' '\(binary.path)' remote

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let fresh = PlanCopy(dir: f.base.appendingPathComponent("fresh-copy"))
        let session = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: fresh,
                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 5)
        let heard = ProgressBox(), finished = DispatchSemaphore(value: 0)
        session.bring(progress: { heard.add($0) }, done: { heard.failure = $0; finished.signal() })
        finished.wait()
        if let failure = heard.failure { throw failure }
        #expect(heard.all.last.map { $0.filesDone == $0.files && $0.files >= 5 } == true)
        #expect(try Store.load(fresh.dir).item("T1")?.title == "One")
        // with the host away the end is the reason, and nothing is half made
        try Data().write(to: down)
        let never = PlanCopy(dir: f.base.appendingPathComponent("never-copy"))
        let away = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: never,
                                 environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 5)
        away.bring(progress: { _ in }, done: { heard.failure = $0; finished.signal() })
        finished.wait()
        #expect(heard.failure.map { "\($0)".contains("cannot reach the plan's host") } == true)
        #expect(never.state == nil)
    }

    private final class ProgressBox: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [PlanCopy.Progress] = []
        var failure: Error?
        var all: [PlanCopy.Progress] { lock.lock(); defer { lock.unlock() }; return seen }
        func add(_ value: PlanCopy.Progress) { lock.lock(); seen.append(value); lock.unlock() }
    }

    @Test func aHostThatStopsAnsweringIsGivenUpOnAfterTheLimit() async {
        // The watchdog needs the shared dispatch queue. Other tests can occupy it
        // longer than this entire deadline, so measure the round trip in its own process.
        await #expect(processExitsWith: .success) { try PlanRequestTests().checkSilentHost() }
    }

    private func checkSilentHost() throws {
        let f = try Fixture()
        let script = f.base.appendingPathComponent("ssh-silent")
        try writeStandIn("""
        #!/bin/sh
        read -r request || exit 1
        echo $$ > "$0.pid"
        exec sleep 30

        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        let session = RemoteSession(plan: try RemotePlan("ssh://tester@host.example.org" + f.plan.path), copy: f.copy,
                                    environment: ["BOCKA_SSH": script.path, "PATH": "/usr/bin:/bin"], timeout: 0.5)
        let started = DispatchTime.now()
        #expect(throws: StoreError.self) { try session.fill() }
        let finished = DispatchTime.now()
        #expect(finished >= started + .milliseconds(500), "the login failed before the timeout")
        #expect(finished < started + .seconds(5))
        #expect(session.away != nil)
        let text = try String(contentsOf: script.appendingPathExtension("pid"), encoding: .utf8)
        let pid = try #require(pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        #expect(kill(pid, 0) == -1 && errno == ESRCH, "the silent login is still running")
    }

    private final class OutcomeBox: @unchecked Sendable { var value = RemoteSession.Outcome.same }

    @Test func everyRequestSurvivesTheWire() throws {
        let set = ChangeSet(summary: "s", changes: [FileChange(path: "items/T/T1.md", before: Array("old\n".utf8), after: nil),
                                                    FileChange(path: "items/T/T2.md", before: nil, after: [0, 255, 10])], createdID: "T2")
        let all: [PlanRequest] = [
            .setStatus(id: "T1", status: .partial, note: "n", evidence: ["pr:1"]), .reorder(id: "T1", position: .after("T2")),
            .move(id: "T1", parent: "T", position: .end), .create(parent: "T", title: "t", size: nil),
            .edit(id: "T1", edit: ItemEdit()), .edit(id: "T1", edit: ItemEdit(size: .some("M"), keepsBody: true, runsOn: ["a"], markers: [])),
            .edit(id: "T1", edit: ItemEdit(size: .some(nil), verified: "today")),
            .editNote(name: "01-a", edit: NoteEdit(title: "t", body: "b")), .retireNote(name: "01-a"),
            .link(id: "T1", type: .sameAs, target: "T2"), .unlink(id: "T1", type: .related, target: "T2"),
            .setPriority(id: "T1", place: .before("T2")), .setPriority(id: "T1", place: nil), .setReviewed(id: "T1", reviewed: false),
            .setHold(id: "T1", reason: nil, until: nil), .setOwnerDecision(id: "T1", question: "q", options: [OwnerOption("a", why: "w")]),
            .setOwnerOptions(id: "T1", options: []), .discuss(id: "T1", comment: "two\nlines"), .answerDecision(id: "T1", answer: "a"),
            .attachPicture(id: "T1", bytes: Data([137, 80, 78, 71, 0]), caption: "c"), .setOwnerAction(id: "T1", action: nil),
            .confirmAction(id: "T1"), .reportProblem(id: "T1", comment: nil), .claim(id: "T1", name: "n", ttl: nil, place: ClaimPlace(pane: "p", machine: "m")),
            .release(id: "T1"), .createProject(letters: "AB", title: "t"), .undo(set), .redo(set),
        ]
        for request in all {
            let line = try JSONEncoder().encode(request)
            #expect(!line.contains(0x0A))
            #expect(try JSONDecoder().decode(PlanRequest.self, from: line) == request, "\(request)")
        }
        // a file's bytes travel as base64, not as a list of numbers
        #expect(String(decoding: try JSONEncoder().encode(set), as: UTF8.self).contains("b2xkCg=="))
    }
}
