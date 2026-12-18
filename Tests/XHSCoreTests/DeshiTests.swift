import Foundation
import Testing
@testable import XHSCore

@Suite struct DeshiTests {
    @Test func deshiKindFlagsPermissionsAndLegacyDecoding() throws {
        #expect(HarnessKind.deshi.isAgent)
        #expect(HarnessKind.deshi.usesRunner)
        #expect(HarnessKind.pi.usesRunner)
        #expect(!HarnessKind.claude.usesRunner)
        #expect(HarnessKind.deshi.title == "Deshi")
        #expect(HarnessKind.deshi.rawValue == "deshi")

        #expect(Permissions.canAsk(.deshi))
        #expect(!Permissions.unrestricted(.deshi, ticked: false))
        #expect(Permissions.unrestricted(.deshi, ticked: true))

        // Saved pane/preference files created before the rename decode "harness" as .deshi.
        #expect(HarnessKind.fromSaved("harness") == .deshi)
        #expect(HarnessKind.fromSaved("deshi") == .deshi)
        let decoded = try JSONDecoder().decode(HarnessKind.self, from: Data("\"harness\"".utf8))
        #expect(decoded == .deshi)
    }

    @Test func deshiBusRequiresTheIdleComposer() {
        let idle = ["earlier output", "──────────────────", "❯ ", "──────────────────", "Deshi · local · ctx 1k/8k"]
        #expect(Composer.shown(kind: .deshi, lines: idle, cursorLine: nil) == true)
        #expect(Composer.shownEmpty(kind: .deshi, screen: idle.joined(separator: "\n")))
        #expect(Composer.shown(kind: .deshi, lines: Array(idle.dropLast()), cursorLine: nil) == false)
        var busy = idle
        busy[2] = "● working…"
        #expect(Composer.shown(kind: .deshi, lines: busy, cursorLine: nil) == false)
    }

    @Test func deshiOfflineMessageNamesDeshi() {
        let message = Launcher.runnerOfflinePlan(kind: .deshi).args.last ?? ""
        #expect(message.contains("add Deshi again"))
        #expect(!message.contains("add pi again"))
    }

    @MainActor
    @Test func workerBoundaryIsSingleUseAndScopedToRecipient() throws {
        let bus = Bus()
        bus.submitDelay = 0
        let io = MockIO(kind: .deshi)
        io.screen = "──────────────────\n❯ \n──────────────────\nDeshi · local · ctx 1k/8k"
        let worker = bus.add(name: "worker", kind: .deshi, io: io)
        let lead = bus.add(name: "lead", kind: .codex, io: MockIO())
        bus.setState("worker", .running)
        let data = try JSONSerialization.data(withJSONObject: ["pane": "worker", "text": "next work"])
        #expect(bus.handle(path: "/new-task", token: lead, body: data).status == 200)
        #expect(io.typed.isEmpty)
        bus.setState("worker", .idle)
        let line = try #require(io.typed.split(separator: "\r").first)
        #expect(line.hasPrefix("[from: lead] [deshi-task:"))
        let take = try JSONSerialization.data(withJSONObject: ["line": String(line)])
        #expect(bus.handle(path: "/take-task", token: lead, body: take).status == 409)
        let got = bus.handle(path: "/take-task", token: worker, body: take)
        #expect(got.status == 200)
        #expect(String(decoding: got.body, as: UTF8.self).contains("[from: lead] next work"))
        #expect(bus.handle(path: "/take-task", token: worker, body: take).status == 409)
        let id = UUID().uuidString.lowercased()
        let hook = try JSONSerialization.data(withJSONObject: ["hook_event_name": "UserPromptSubmit", "session_id": id])
        _ = bus.handle(path: "/hook", token: worker, body: hook)
        #expect(bus.sessionId("worker") == id)
        #expect(bus.info("worker")?.json["session_id"] as? String == id)
    }

    @MainActor
    @Test func receiptTracksTheNewMessageWhenOnlyAnOlderAssignmentLeaves() {
        let rig = PromptHookLostTests.Rig(kind: .deshi, submitDelay: 0.15)
        rig.bus.setState("worker", .idle)
        rig.io.screen = ""
        let input = body(["pane": "worker", "text": "next work"])
        let first = rig.bus.handle(path: "/new-task", token: rig.sender, body: input)
        #expect(json(first.body)["delivered"] as? Bool == false)
        rig.io.screen = "──────────────────\n❯ \n──────────────────\nDeshi · local · ctx 1k/8k"
        let receipt = rig.send("follow up")
        #expect(rig.io.typed.contains("[deshi-task:"))
        #expect(!rig.io.typed.contains("follow up"))
        #expect(receipt["queued"] as? Int == 1)
        #expect(receipt["delivered"] as? Bool == false)
        #expect(rig.recorded("send").last?["outcome"] as? String == "queued")
    }

    @MainActor
    @Test func queuedAssignmentUsesSenderAtDelivery() throws {
        let bus = Bus()
        bus.submitDelay = 0
        let io = MockIO(kind: .deshi)
        io.screen = "──────────────────\n❯ \n──────────────────\nDeshi · local · ctx 1k/8k"
        let worker = bus.add(name: "worker", kind: .deshi, io: io)
        let lead = bus.add(name: "lead", kind: .codex, io: MockIO())
        bus.setState("worker", .running)
        let data = try JSONSerialization.data(withJSONObject: ["pane": "worker", "text": "next work"])
        #expect(bus.handle(path: "/new-task", token: lead, body: data).status == 200)
        #expect(bus.rename("lead", to: "other") == nil)
        #expect(bus.rename("worker", to: "receiver") == nil)
        bus.remove("other")
        #expect(io.typed.isEmpty)
        bus.setState("receiver", .idle)
        let line = try #require(io.typed.split(separator: "\r").first)
        #expect(line.hasPrefix("[from: other] [deshi-task:"))
        let take = try JSONSerialization.data(withJSONObject: ["line": String(line)])
        let got = bus.handle(path: "/take-task", token: worker, body: take)
        #expect(got.status == 200)
        #expect(String(decoding: got.body, as: UTF8.self).contains("[from: other] next work"))
    }

    @MainActor
    @Test(arguments: ["exit", "SessionStart", "setSession", "UserPromptSubmit"])
    func deliveredTicketExpiresAtBoundary(_ boundary: String) throws {
        let bus = Bus()
        bus.submitDelay = 0
        let io = MockIO(kind: .deshi)
        io.screen = "──────────────────\n❯ \n──────────────────\nDeshi · local · ctx 1k/8k"
        let worker = bus.add(name: "worker", kind: .deshi, io: io)
        let lead = bus.add(name: "lead", kind: .codex, io: MockIO())
        bus.setSession("worker", UUID().uuidString.lowercased())
        bus.setState("worker", .idle)
        let data = try JSONSerialization.data(withJSONObject: ["pane": "worker", "text": "next work"])
        #expect(bus.handle(path: "/new-task", token: lead, body: data).status == 200)
        let line = try #require(io.typed.split(separator: "\r").first)
        let id = UUID().uuidString.lowercased()
        switch boundary {
        case "exit": bus.setState("worker", .exited)
        case "setSession": bus.setSession("worker", id)
        default:
            let hook = try JSONSerialization.data(withJSONObject: ["hook_event_name": boundary, "session_id": id])
            #expect(bus.handle(path: "/hook", token: worker, body: hook).status == 200)
        }
        let take = try JSONSerialization.data(withJSONObject: ["line": String(line)])
        #expect(bus.handle(path: "/take-task", token: worker, body: take).status == 409)
    }

    @Test func unattendedLeavesTheSkipPreferenceAlone() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        Permissions.remember(.deshi, ticked: false, unattended: true, in: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        Permissions.remember(.deshi, ticked: true, in: file)
        let modes = Permissions.launchModes(.deshi, unrestricted: true, unattended: true)
        #expect(!modes.unrestricted)
        Permissions.remember(.deshi, ticked: modes.unrestricted, unattended: modes.unattended, in: file)
        #expect(Permissions.remembered(file) == [.deshi])
        #expect(Permissions.launchModes(.deshi, unrestricted: true, unattended: false).unrestricted)
    }

    @Test func deshiSuppliesItsOwnToolAndApprovalGuidance() {
        for model in ["Inkling-2-Mini", "other"] {
            for unattended in [false, true] {
                let words = Launcher.harnessWords(kind: .deshi, paneName: "worker", port: 7788,
                                                   runnerModel: model, unattended: unattended)
                #expect(words.last == .literal("You are in Dojo pane worker."))
                #expect(words.filter { $0 == .literal("--append-system-prompt") }.count == 1)
            }
        }
    }

    @Test func workerLaunch() {
        let model = "Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix.gguf"
        let base = Launcher.harnessWords(kind: .deshi, paneName: "worker", port: 7788, runnerModel: model)
        #expect(base.contains(.literal("--profile")))
        #expect(base.contains(.literal("inkling-2-mini")))
        #expect(!base.contains(.literal("--unattended")))
        let authorized = Launcher.harnessWords(kind: .deshi, paneName: "worker", port: 7788,
                                               runnerModel: model, unattended: true)
        #expect(authorized.contains(.literal("--unattended")))
        #expect(!authorized.contains(.literal("--dangerously-skip-permissions")))
        let other = Launcher.harnessWords(kind: .deshi, paneName: "worker", port: 7788, runnerModel: "other")
        #expect(!other.contains(.literal("--profile")))
    }

    @MainActor
    @Test func workerStopReason() throws {
        let bus = Bus()
        let token = bus.add(name: "worker", kind: .deshi, io: MockIO())
        func hook(_ event: [String: Any]) throws {
            let data = try JSONSerialization.data(withJSONObject: event)
            #expect(bus.handle(path: "/hook", token: token, body: data).status == 200)
        }
        try hook(["hook_event_name": "Stop", "reason": "step_limit", "limit": 4, "count": 4])
        #expect(bus.info("worker")?.state == .idle)
        #expect(bus.info("worker")?.json["reason"] as? String == "step_limit")
        #expect(bus.info("worker")?.json["count"] as? Int == 4)
        try hook(["hook_event_name": "UserPromptSubmit"])
        #expect(bus.info("worker")?.json["reason"] == nil)
    }

    @Test func deshiLaunchWords() {
        let words = Launcher.harnessWords(
            kind: .deshi,
            paneName: "deshi-1",
            port: 7788,
            runnerModel: "kvist-14b",
            unrestricted: true,
            session: "sess-123"
        )
        let literals = words.compactMap { word -> String? in
            if case .literal(let s) = word { return s }
            return nil
        }
        #expect(literals.first == "deshi")
        #expect(literals.contains("--model"))
        #expect(literals.contains("kvist-14b"))
        #expect(literals.contains("--session-id"))
        #expect(literals.contains("sess-123"))
        #expect(literals.contains("--dangerously-skip-permissions"))
        #expect(literals.contains("--append-system-prompt"))
    }

    @Test func runnerContextSaveLoadAndEffectiveFlags() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-ctx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("context")

        #expect(RunnerContext.load(file) == "")
        RunnerContext.save("131072", to: file)
        #expect(RunnerContext.load(file) == "131072")
        #expect(RunnerContext.displayLabel(for: "131072", autoFlags: "-c 32768 --mlock") == "128k")
        #expect(RunnerContext.displayLabel(for: "", autoFlags: "-c 32768 --mlock") == "Auto (32k)")
        #expect(RunnerContext.effectiveFlags("-c 32768 --mlock", context: "131072") == "-c 131072 --mlock")
        #expect(RunnerContext.effectiveFlags("--kv q8 --mlock", context: "65536") == "--kv q8 --mlock -c 65536")
        #expect(RunnerContext.effectiveFlags("-c 32768 --mlock", context: "") == "-c 32768 --mlock")

        // Saving Auto clears the file; below-minimum values are rejected.
        RunnerContext.save("", to: file)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        RunnerContext.save("4096", to: file)
        #expect(RunnerContext.load(file) == "")
    }

    @Test func runnerLocalOverrideLoadParkAndRestore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let localFile = dir.appendingPathComponent("local")
        try "file=/tmp/Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix.gguf\nargs=-c 167936 --kv q8\n"
            .write(to: localFile, atomically: true, encoding: .utf8)

        let loaded = try #require(RunnerLocalOverride.load(in: dir))
        #expect(loaded.active)
        #expect(loaded.id == "Inkling-2-Mini-selective-q6_k-expiq3_xxs-mix")
        #expect(loaded.args == "-c 167936 --kv q8")

        RunnerLocalOverride.setActive(false, in: dir)
        let parked = try #require(RunnerLocalOverride.load(in: dir))
        #expect(!parked.active)
        #expect(!FileManager.default.fileExists(atPath: localFile.path))

        RunnerLocalOverride.setActive(true, in: dir)
        let restored = try #require(RunnerLocalOverride.load(in: dir))
        #expect(restored.active)
    }

    /// D78: what the picker says under its model while ~/.dojo/runner/local is in place. Runner's start script
    /// serves nothing from a file it cannot use, so the picker says what is wrong in place of only a model.
    @Test func thePickerExplainsAnOverrideInPlace() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-local-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let gguf = dir.appendingPathComponent("my.gguf").path
        try Data().write(to: URL(fileURLWithPath: gguf))
        func note(_ text: String) throws -> RunnerLocalOverride.Note? {
            try text.write(to: dir.appendingPathComponent("local"), atomically: true, encoding: .utf8)
            return RunnerLocalOverride.note(in: dir)
        }
        #expect(RunnerLocalOverride.note(in: dir) == nil, "no override, nothing to explain")
        let good = try #require(try note("# mine\nfile=\(gguf)\nargs=-c 32768 --kv q8\nenv=A_1=x B=\n"))
        #expect(!good.warns)
        #expect(good.text.contains("~/.dojo/runner/local") && good.text.contains("sets it aside"))
        for (text, reason) in [("args=-c 1\n", "it names no file"), ("file=my.gguf\n", "must be an absolute path"),
                               ("file=/nowhere/x.gguf\n", "/nowhere/x.gguf, which is not there"), ("file=\(dir.path)\n", "which is not there"),
                               ("file=\(gguf)\nmodel=x\n", "unknown key 'model'"), ("just words\n", "'just words' is not key=value"),
                               ("file=\(gguf)\nargs=-c 1 --port 9\n", "args may not set --port"), ("file=\(gguf)\nenv=1A=x\n", "env '1A=x' is not NAME=VALUE"),
                               ("file=\(gguf)\nenv=A\n", "env 'A' is not NAME=VALUE")] {
            let bad = try #require(try note(text), "\(text)")
            #expect(bad.warns && bad.text.contains(reason), "\(text) gave \(bad.text)")
        }
        RunnerLocalOverride.setActive(false, in: dir)
        #expect(RunnerLocalOverride.note(in: dir) == nil, "set aside, it stops nothing")
    }

    /// D89: an override written by hand while another is parked. Parking it keeps both: the one parked before
    /// moves to a dated name, and a second one in the same second does not take its place.
    @Test func parkingAnOverrideNeverLosesTheOneParkedBefore() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("dojo-local-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        func write(_ text: String, _ name: String) throws { try text.write(to: dir.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        func kept() throws -> Set<String> {
            Set(try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).map { try String(contentsOf: $0, encoding: .utf8) })
        }
        let at = Date(timeIntervalSince1970: 1_765_800_000)
        try write("file=/m/one.gguf\n", "local.saved")
        try write("file=/m/two.gguf\n", "local")
        RunnerLocalOverride.setActive(false, in: dir, now: at)
        #expect(try kept() == ["file=/m/one.gguf\n", "file=/m/two.gguf\n"])
        #expect(RunnerLocalOverride.load(in: dir)?.file == "/m/two.gguf", "the one just parked is the one offered")
        try write("file=/m/three.gguf\n", "local")
        RunnerLocalOverride.setActive(false, in: dir, now: at)
        #expect(try kept() == ["file=/m/one.gguf\n", "file=/m/two.gguf\n", "file=/m/three.gguf\n"])
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("local").path))
        let names = try fm.contentsOfDirectory(atPath: dir.path)
        #expect(names.allSatisfy { $0.hasPrefix("local.saved") }, "\(names)")
    }

    @MainActor
    @Test func taskProgressDeliveryClearingAndSessionSwitch() throws {
        let bus = Bus()
        bus.submitDelay = 0
        var changes = 0
        bus.onChange = { changes += 1 }
        let beeToken = bus.add(name: "bee", kind: .deshi, io: MockIO())
        let owlToken = bus.add(name: "owl", kind: .deshi, io: MockIO())

        func sendHook(_ token: String, _ payload: [String: Any]) -> Int {
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            return bus.handle(path: "/hook", token: token, body: data).status
        }

        // SessionStart binds bee to session s1 without setting resume sessionId yet.
        #expect(sendHook(beeToken, ["hook_event_name": "SessionStart", "model": "kvist-14b", "session_id": "sess-1"]) == 200)
        #expect(bus.info("bee")?.state == .idle)
        #expect(bus.sessionId("bee") == nil)

        // Delivery: TaskProgress updates counts + active task on bee only (and does not change state or resume sessionId).
        changes = 0
        #expect(sendHook(beeToken, [
            "hook_event_name": "TaskProgress",
            "session_id": "sess-1",
            "done": 1,
            "total": 3,
            "active": "Wire Bus.swift\nwith control\u{001B}[31m",
            "tasks": [["id": "t1", "content": "Wire Bus.swift", "status": "in_progress"]],
        ]) == 200)
        #expect(changes == 1)
        let info1 = try #require(bus.info("bee"))
        #expect(info1.state == .idle)
        #expect(bus.sessionId("bee") == nil)
        #expect(info1.progress == Bus.TaskProgress(sessionId: "sess-1", done: 1, total: 3, active: "Wire Bus.swiftwith control[31m"))
        #expect(info1.progress?.summary() == "1/3 \u{00B7} Wire Bus.swiftwith control[31m")
        #expect(bus.info("owl")?.progress == nil)

        // Another pane cannot spoof bee's progress by naming "pane": "bee" in the body.
        #expect(sendHook(owlToken, [
            "hook_event_name": "TaskProgress",
            "pane": "bee",
            "session_id": "owl-1",
            "done": 2,
            "total": 2,
            "active": "Owl work",
        ]) == 200)
        #expect(bus.info("bee")?.progress?.done == 1)
        #expect(bus.info("owl")?.progress?.done == 2)

        // LiveState publishes progress to live.json for Bocka without leaking session_id.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-progress-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let live = LiveState(url: dir.appendingPathComponent("live.json"))
        live.write(bus.all)
        let rawLive = try String(contentsOf: live.url, encoding: .utf8)
        #expect(!rawLive.contains("sess-1"))
        #expect(!rawLive.contains("owl-1"))
        let livePanes = try #require(LiveState.read(live.url))
        let beeLive = try #require(livePanes.first { $0["name"] as? String == "bee" })
        let beeProg = try #require(beeLive["progress"] as? [String: Any])
        #expect((beeProg["done"] as? NSNumber)?.intValue == 1)
        #expect((beeProg["total"] as? NSNumber)?.intValue == 3)
        #expect(beeProg["active"] as? String == "Wire Bus.swiftwith control[31m")

        // Clearing: total == 0 clears progress and drops "progress" from live.json.
        #expect(sendHook(beeToken, [
            "hook_event_name": "TaskProgress",
            "session_id": "sess-1",
            "done": 0,
            "total": 0,
            "tasks": [],
        ]) == 200)
        #expect(bus.info("bee")?.progress == nil)
        live.write(bus.all)
        let clearedLive = try #require(LiveState.read(live.url))
        let beeCleared = try #require(clearedLive.first { $0["name"] as? String == "bee" })
        #expect(beeCleared["progress"] == nil)

        // Restore progress in sess-1, then switch to sess-2 via SessionStart -> stale progress clears.
        #expect(sendHook(beeToken, [
            "hook_event_name": "TaskProgress",
            "session_id": "sess-1",
            "done": 2,
            "total": 4,
            "active": "Old session step",
        ]) == 200)
        #expect(bus.info("bee")?.progress?.done == 2)

        #expect(sendHook(beeToken, [
            "hook_event_name": "SessionStart",
            "model": "kvist-14b",
            "session_id": "sess-2",
        ]) == 200)
        #expect(bus.info("bee")?.progress == nil)

        // A late/stale TaskProgress from sess-1 is ignored after switching to sess-2.
        #expect(sendHook(beeToken, [
            "hook_event_name": "TaskProgress",
            "session_id": "sess-1",
            "done": 3,
            "total": 4,
            "active": "Stale update",
        ]) == 200)
        #expect(bus.info("bee")?.progress == nil)

        // TaskProgress for the new session sess-2 is accepted cleanly.
        #expect(sendHook(beeToken, [
            "hook_event_name": "TaskProgress",
            "session_id": "sess-2",
            "done": 1,
            "total": 2,
            "active": "New session step",
        ]) == 200)
        #expect(bus.info("bee")?.progress == Bus.TaskProgress(sessionId: "sess-2", done: 1, total: 2, active: "New session step"))

        // Pane exit clears progress cleanly.
        bus.setState("bee", .exited)
        #expect(bus.info("bee")?.progress == nil)
    }

    @MainActor
    @Test func taskProgressSeqPreventsReorderedClearAndSessionSwitchRaces() throws {
        let bus = Bus()
        bus.submitDelay = 0
        let beeToken = bus.add(name: "bee", kind: .deshi, io: MockIO())

        func sendHook(_ payload: [String: Any]) -> Int {
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
            return bus.handle(path: "/hook", token: beeToken, body: data).status
        }

        // Session 1 starts (seq 1).
        #expect(sendHook(["hook_event_name": "SessionStart", "session_id": "s1", "seq": 1]) == 200)

        // Reordered clear: clear (seq 3) arrives BEFORE the preceding nonempty snapshot (seq 2).
        #expect(sendHook(["hook_event_name": "TaskProgress", "session_id": "s1", "seq": 3, "done": 0, "total": 0]) == 200)
        #expect(bus.info("bee")?.progress == nil)
        #expect(sendHook(["hook_event_name": "TaskProgress", "session_id": "s1", "seq": 2, "done": 1, "total": 3, "active": "Stale work"]) == 200)
        #expect(bus.info("bee")?.progress == nil, "delayed older snapshot must not resurrect cleared progress")

        // Reordered session switch: s2's first TaskProgress (seq 5) arrives BEFORE s2's SessionStart (seq 4).
        #expect(sendHook(["hook_event_name": "TaskProgress", "session_id": "s2", "seq": 5, "done": 1, "total": 2, "active": "New s2 task"]) == 200)
        #expect(bus.info("bee")?.progress == Bus.TaskProgress(sessionId: "s2", done: 1, total: 2, active: "New s2 task"))

        // Late SessionStart for s2 (seq 4) must NOT clobber s2's newer TaskProgress (seq 5).
        #expect(sendHook(["hook_event_name": "SessionStart", "session_id": "s2", "seq": 4]) == 200)
        #expect(bus.info("bee")?.progress == Bus.TaskProgress(sessionId: "s2", done: 1, total: 2, active: "New s2 task"))

        // Late stale TaskProgress from s1 (seq 3) must remain ignored.
        #expect(sendHook(["hook_event_name": "TaskProgress", "session_id": "s1", "seq": 3, "done": 2, "total": 2, "active": "Old s1"]) == 200)
        #expect(bus.info("bee")?.progress == Bus.TaskProgress(sessionId: "s2", done: 1, total: 2, active: "New s2 task"))

        // A genuinely newer SessionStart for s3 (seq 6) clears s2's progress.
        #expect(sendHook(["hook_event_name": "SessionStart", "session_id": "s3", "seq": 6]) == 200)
        #expect(bus.info("bee")?.progress == nil)

        // Delayed Stop from an earlier session (seq 7) arriving after session s4 has started
        // and entered running (seq 8, 9) must NOT overwrite s4's resume sessionId or flip state to idle.
        #expect(sendHook(["hook_event_name": "SessionStart", "session_id": "s4", "seq": 8]) == 200)
        #expect(sendHook(["hook_event_name": "UserPromptSubmit", "session_id": "s4", "seq": 9, "prompt": "work"]) == 200)
        #expect(bus.sessionId("bee") == "s4")
        #expect(bus.info("bee")?.state == .running)

        #expect(sendHook(["hook_event_name": "Stop", "session_id": "s3", "seq": 7]) == 200)
        #expect(bus.sessionId("bee") == "s4", "delayed Stop must not restore older resume session")
        #expect(bus.info("bee")?.state == .running, "delayed Stop must not mark active session idle")
    }
}
