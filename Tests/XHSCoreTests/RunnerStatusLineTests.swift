import Foundation
import Testing
@testable import XHSCore

@Suite struct RunnerStatusLineTests {
    private func contract(_ file: String) throws -> [String: Any] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bytes = try Data(contentsOf: root.appendingPathComponent("dojo-runner/tests/contract/\(file).json"))
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func frame(_ fields: [String: Any], id: String = "watch-1") throws -> Data {
        var body = fields
        body["schema"] = RunnerControl.schema
        body["id"] = id
        return try JSONSerialization.data(withJSONObject: body)
    }

    @Test func tabCountsLocalRunnersEvenWithoutAFocusedRole() throws {
        var state = RunnerStatusState(id: "watch-1")
        #expect(state.badge == nil)
        let endpoint: [String: Any] = ["endpoint_id": "remote", "name": "remote", "reachable": true]
        try state.receive(frame(["ok": true, "result": ["instances": [], "endpoints": [endpoint]]]))
        #expect(state.badge?.label == "Stopped")
        func update(_ id: String, _ phase: String, paused: Bool = false) throws {
            var item: [String: Any] = ["instance_id": id, "name": id, "state": phase, "active_requests": 0]
            if paused { item["pause"] = ["method": "stop"] }
            try state.receive(frame(["event": "instance", "data": item]))
        }
        try update("one", "starting")
        #expect(state.badge?.label == "Starting")
        try update("one", "serving")
        #expect(state.line(focus: nil, at: Date()) == nil)
        #expect(state.badge?.label == "Running")
        try update("two", "serving")
        #expect(state.badge?.label == "2 running")
        try update("one", "stopped", paused: true)
        #expect(state.badge?.label == "Running")
        try update("two", "unloaded")
        #expect(state.badge?.label == "Unloaded")
        try update("two", "loading")
        #expect(state.badge?.label == "Loading")
        try update("two", "draining")
        #expect(state.badge?.label == "Draining")
        try update("two", "stopping")
        #expect(state.badge?.label == "Stopping")
        try state.receive(frame(["event": "removed", "data": ["object": "instance", "id": "two"]]))
        #expect(state.badge?.label == "Paused")
        try update("one", "failed")
        #expect(state.badge?.label == "Failed")
        try update("one", "other")
        #expect(state.badge?.label == "Unknown")
    }

    @Test func focusScopeSelectsTheFocusedLocalRunnerPaneOrFallsBackToPrimary() {
        let primary = RunnerRoles.Target(url: "http://127.0.0.1:18200/v1", model: "main.gguf", role: "primary", instance: "i-1")
        let helper = RunnerRoles.Target(url: "http://127.0.0.1:18201/v1", model: "fast.gguf", role: "helper", instance: "i-2")
        let panes: [(id: String, live: Bool, target: RunnerRoles.Target?)] = [
            ("pi-1", true, helper),
            ("deshi-1", true, primary),
            ("claude-1", true, nil),
            ("ssh-pi", true, nil),
            ("dead-pi", false, helper),
        ]
        #expect(RunnerStatusLine.focusTarget(shown: .all, focusedPane: "pi-1", panes: panes) == helper)
        #expect(RunnerStatusLine.focusTarget(shown: .pane("pi-1"), focusedPane: "claude-1", panes: panes) == helper)
        #expect(RunnerStatusLine.focusTarget(shown: .all, focusedPane: "claude-1", panes: panes) == nil)
        #expect(RunnerStatusLine.focusTarget(shown: .all, focusedPane: "ssh-pi", panes: panes) == nil)
        #expect(RunnerStatusLine.focusTarget(shown: .all, focusedPane: "dead-pi", panes: panes) == nil)
        #expect(RunnerStatusLine.focusTarget(shown: .bocka, focusedPane: "pi-1", panes: panes) == nil)
        #expect(RunnerStatusLine.focusTarget(shown: .runner, focusedPane: "pi-1", panes: panes) == nil)
    }

    @Test func contractFixturesRenderDiscreteMemoryBoundedDecodeTrendAndReuse() throws {
        var status = try contract("status")
        let telemetry = try contract("telemetry")
        let turnsFile = try contract("turns")
        var server = try #require((telemetry["telemetry"] as? [[String: Any]])?.first)
        let baseTurn = try #require((turnsFile["turns"] as? [[String: Any]])?.first)
        let instanceID = try #require(server["instance_id"] as? String)

        var instances = try #require(status["instances"] as? [[String: Any]])
        instances[0]["instance_id"] = instanceID
        instances[0]["profile"] = "inkling-q4"
        instances[0]["resident_model"] = "Inkling 2 Mini"
        instances[0]["state"] = "serving"
        status["instances"] = instances
        status["roles"] = [
            "revision": 3,
            "roles": ["primary": ["profile_id": "inkling-q4"], "helper": ["endpoint_id": "e-1a27bbc0ab9-3"]],
            "harness_roles": ["pi": "primary", "deshi": "primary"],
        ]

        var state = RunnerStatusState(id: "watch-1")
        try state.receive(frame(["ok": true, "result": status]))
        try state.receive(frame(["event": "telemetry", "data": server]))

        // Feed 62 finished turns across two load generations; only the newest 60 stay.
        for index in 0..<62 {
            var turn = baseTurn
            turn["request_id"] = String(format: "turn-%03d", index)
            turn["ended_at"] = String(format: "2026-12-18T12:%02d:%02d.000Z", index / 60, index % 60)
            turn["load_generation"] = index < 30 ? 1 : 2
            var decode = try #require(turn["decode"] as? [String: Any])
            var tokS = try #require(decode["tok_s"] as? [String: Any])
            tokS["value"] = index == 61 ? 31.0 : Double(10 + (index % 20))
            decode["tok_s"] = tokS
            turn["decode"] = decode
            try state.receive(frame(["event": "turn", "data": turn]))
        }

        let now = Date(timeIntervalSince1970: 1_797_598_000)
        let line = try #require(state.line(focus: nil, at: now))
        #expect(line.instanceID == instanceID)
        #expect(line.scope == "Primary · Inkling 2 Mini")
        #expect(line.condition == "Reading the prompt: 8,200 of 41,200 tokens")
        #expect(line.conditionCode == "rebuilding_prefix")
        #expect(line.tone == .active)
        #expect(line.memory.label == "Live")
        #expect(line.memory.meter == RunnerMeter(runner: 0.75, other: 0.0625))
        #expect(line.memory.figure == "13.00 of 16.00 GiB")
        #expect(line.decode.rate == "31 tok/s")
        #expect(line.decode.samples.count == 60)
        #expect(line.decode.samples.first?.tokPerSecond == 12.0)
        #expect(line.decode.samples.last?.tokPerSecond == 31.0)
        #expect(line.decode.samples.last?.normalized == 1.0)
        #expect(line.decode.samples.filter(\.newLoad).count == 1)
        #expect(line.reuse.text == "92.2% reused")
        #expect(line.slots.text == "1 of 2 busy")
        // Rebuilding prefix with 1 busy slot is not idle, so Yield GPU must not appear.
        #expect(line.action == nil)

        // Switching focus to a Helper pane bound to the attached endpoint shows Helper and no managed action.
        let helperFocus = RunnerRoles.Target(url: "http://127.0.0.1:8080/v1", model: "External Coder", role: "helper", instance: nil, endpoint: "e-1a27bbc0ab9-3")
        let helperLine = try #require(state.line(focus: helperFocus, at: now))
        #expect(helperLine.scope == "Helper · External Coder")
        #expect(helperLine.endpointID == "e-1a27bbc0ab9-3")
        #expect(helperLine.action == nil)

        // Evicting a turn removes it cleanly.
        server["name"] = "primary-coder"
        try state.receive(frame(["event": "removed", "data": ["object": "turn", "id": "turn-061"]]))
        let afterEvict = try #require(state.line(focus: nil, at: now))
        #expect(afterEvict.decode.samples.count == 59)
    }

    @Test func missingAndStaleReadingsNeverShowZeroOrAnEmptyBar() throws {
        var address = try #require(URLComponents(string: "http://127.0.0.1:8080"))
        address.user = "user"
        address.password = "secret"
        let endpoint = try #require(address.string)
        let status: [String: Any] = [
            "supervisor": ["protocol": 1],
            "roles": ["revision": 1, "roles": ["primary": ["endpoint_id": "e-1"]]],
            "instances": [],
            "endpoints": [["endpoint_id": "e-1", "name": "attached", "url": endpoint, "reachable": true]],
            "operations": [],
        ]
        var state = RunnerStatusState(id: "watch-2")
        try state.receive(frame(["ok": true, "result": status], id: "watch-2"))

        let unavailableMeasure: (String, String) -> [String: Any] = { unit, reason in
            ["value": NSNull(), "unit": unit, "at": NSNull(), "source": "driver", "state": "unavailable", "reason": reason]
        }
        let server: [String: Any] = [
            "instance_id": NSNull(),
            "endpoint_id": "e-1",
            "name": "attached",
            "condition": ["code": "idle", "message": "Ready", "since": "2026-01-01T00:00:00Z"],
            "slots": ["total": unavailableMeasure("slots", "foreign server"), "busy": unavailableMeasure("slots", "foreign server")],
            "memory": [
                "bars": [[
                    "memory": "vram",
                    "device": "Shared Slice",
                    "mode": "live",
                    "total": unavailableMeasure("bytes", "shared card"),
                    "this_runner": unavailableMeasure("bytes", "shared card"),
                    "other": unavailableMeasure("bytes", "shared card"),
                    "free": unavailableMeasure("bytes", "shared card"),
                ]]
            ],
        ]
        try state.receive(frame(["event": "telemetry", "data": server], id: "watch-2"))
        let then = Date(timeIntervalSince1970: 1_767_225_661)
        let missing = try #require(state.line(focus: nil, at: then))
        #expect(missing.memory.meter == nil)
        #expect(missing.memory.label.isEmpty)
        #expect(missing.memory.figure == "Not available")
        #expect(missing.decode.rate == "Not available")
        #expect(!missing.decode.hasSparkline)
        #expect(missing.reuse.text == "Not available")
        #expect(missing.slots.text == "Not available")
        #expect(!missing.summary.contains("secret"))

        // Card total + used without per-process figure shows a two-part bar; stale dims and reports age.
        let measured: (Double, String) -> [String: Any] = { value, stateWord in
            ["value": value, "unit": "bytes", "at": "2026-01-01T00:00:00Z", "source": "driver", "state": stateWord, "reason": NSNull()]
        }
        var twoPart = server
        let gib = 1_073_741_824.0
        twoPart["memory"] = ["bars": [[
            "memory": "vram", "device": "Card", "mode": "live",
            "total": measured(16 * gib, "measured"),
            "this_runner": unavailableMeasure("bytes", "no pid figure"),
            "other": measured(10 * gib, "measured"),
            "free": measured(6 * gib, "measured"),
        ]]]
        try state.receive(frame(["event": "telemetry", "data": twoPart], id: "watch-2"))
        let cardOnly = try #require(state.line(focus: nil, at: then))
        #expect(cardOnly.memory.meter == RunnerMeter(runner: 0, other: 0.625))
        #expect(cardOnly.memory.figure == "10.00 of 16.00 GiB")

        var staleServer = server
        staleServer["memory"] = ["bars": [[
            "memory": "vram", "device": "Card", "mode": "live",
            "total": measured(16 * gib, "stale"),
            "this_runner": measured(8 * gib, "stale"),
            "other": measured(2 * gib, "stale"),
            "free": measured(6 * gib, "stale"),
        ]]]
        try state.receive(frame(["event": "telemetry", "data": staleServer], id: "watch-2"))
        let staleLine = try #require(state.line(focus: nil, at: then))
        #expect(staleLine.memory.stale)
        #expect(staleLine.memory.meter == nil)
        #expect(staleLine.memory.figure.contains("stale, 61 s ago"))
    }

    @Test func overrideTracksTheActualInstanceWhileTheRoleChanges() throws {
        var state = RunnerStatusState(id: "watch-1")
        let instance: [String: Any] = ["name": "local", "instance_id": "id", "state": "serving",
            "resident_model": "On disk", "override": ["file": "/m.gguf"]]
        let result: [String: Any] = ["roles": ["revision": 0], "local_override": ["state": "active"], "instances": [instance]]
        try state.receive(frame(["ok": true, "result": result]))
        let now = Date()
        #expect(state.line(focus: nil, at: now)?.scope == "Primary · On disk · override")
        let change: [String: Any] = ["roles": ["primary": ["endpoint_id": "remote"]], "local_override": ["state": "saved"]]
        try state.receive(frame(["event": "role", "data": change]))
        #expect(state.line(focus: nil, at: now)?.scope == "Primary · remote")
        let target = RunnerRoles.Target(url: "http://127.0.0.1:18200/v1", model: "On disk", role: "primary", instance: "id")
        #expect(state.line(focus: target, at: now)?.scope.hasSuffix(" · override") == true)
    }

    @Test func managedOnlyActionOffersYieldWhenIdleAndResumeWhenPaused() throws {
        var state = RunnerStatusState(id: "watch-3")
        let measuredSlots: (Double, Double) -> [String: Any] = { busy, total in
            [
                "busy": ["value": busy, "unit": "slots", "at": "2026-01-01T00:00:00Z", "source": "runner_health", "state": "measured", "reason": NSNull()],
                "total": ["value": total, "unit": "slots", "at": "2026-01-01T00:00:00Z", "source": "runner_capabilities", "state": "measured", "reason": NSNull()],
            ]
        }
        let initial: [String: Any] = [
            "supervisor": ["protocol": 1],
            "roles": ["revision": 1, "roles": ["primary": ["profile_id": "coder"]]],
            "instances": [[
                "instance_id": "i-1", "name": "coder", "origin": "managed", "started_by": "desktop",
                "state": "serving", "profile": "coder", "resident_model": "Coder 7B",
            ]],
            "endpoints": [["endpoint_id": "e-1", "name": "ext", "url": "http://127.0.0.1:8080", "reachable": true]],
            "operations": [],
        ]
        try state.receive(frame(["ok": true, "result": initial], id: "watch-3"))
        try state.receive(frame(["event": "telemetry", "data": [
            "instance_id": "i-1", "name": "coder",
            "condition": ["code": "idle", "message": "Ready"],
            "slots": measuredSlots(0, 2),
        ]], id: "watch-3"))

        let now = Date()
        let idle = try #require(state.line(focus: nil, at: now))
        #expect(idle.action?.kind == .yieldGPU)
        #expect(idle.action?.title == "Yield GPU")

        // A local pane mid-turn hides Yield GPU immediately even before /health polls busy slots.
        let paneBusy = try #require(state.line(focus: nil, at: now, busyInstances: ["i-1"]))
        #expect(paneBusy.action == nil)

        // Unloaded managed instance still offers Yield GPU so the user can hold the GPU free.
        try state.receive(frame(["event": "instance", "data": [
            "instance_id": "i-1", "name": "coder", "origin": "managed", "started_by": "desktop",
            "state": "unloaded", "profile": "coder", "resident_model": NSNull(),
        ]], id: "watch-3"))
        try state.receive(frame(["event": "telemetry", "data": [
            "instance_id": "i-1", "name": "coder",
            "condition": ["code": "unloaded", "message": "Unloaded"],
            "slots": measuredSlots(0, 1),
        ]], id: "watch-3"))
        #expect(state.line(focus: nil, at: now)?.action?.kind == .yieldGPU)

        // The instance event may precede the operation and the next telemetry sample.
        try state.receive(frame(["event": "instance", "data": [
            "instance_id": "i-1", "name": "coder", "origin": "managed", "started_by": "desktop",
            "state": "draining", "profile": "coder", "operation_id": "op-pause",
            "pause": ["method": "stop"],
        ]], id: "watch-3"))
        let draining = try #require(state.line(focus: nil, at: now))
        #expect(draining.condition == "Draining")
        #expect(draining.action == nil)

        // Draining operation hides both Yield GPU and Resume until settled.
        try state.receive(frame(["event": "operation", "data": [
            "operation_id": "op-pause", "phase": "draining", "waiting_for": ["pi-1"],
        ]], id: "watch-3"))
        try state.receive(frame(["event": "instance", "data": [
            "instance_id": "i-1", "name": "coder", "origin": "managed", "started_by": "desktop",
            "state": "draining", "profile": "coder", "operation_id": "op-pause",
            "pause": ["since": "2026-01-01T00:00:00Z", "method": "stop"],
        ]], id: "watch-3"))
        #expect(state.line(focus: nil, at: now)?.action == nil)

        // Settled pause offers Resume.
        try state.receive(frame(["event": "operation", "data": [
            "operation_id": "op-pause", "phase": "done",
        ]], id: "watch-3"))
        try state.receive(frame(["event": "instance", "data": [
            "instance_id": "i-1", "name": "coder", "origin": "managed", "started_by": "desktop",
            "state": "stopped", "profile": "coder", "operation_id": "op-pause",
            "pause": ["since": "2026-01-01T00:00:00Z", "method": "stop", "release": ["message": "5.1 GB of GPU memory released"]],
        ]], id: "watch-3"))
        try state.receive(frame(["event": "telemetry", "data": [
            "instance_id": "i-1", "name": "coder",
            "condition": ["code": "paused", "message": "Paused"],
            "slots": measuredSlots(0, 1),
        ]], id: "watch-3"))
        let paused = try #require(state.line(focus: nil, at: now))
        #expect(paused.condition == "Paused")
        #expect(paused.action?.kind == .resume)
        #expect(paused.action?.title == "Resume")
    }

    @Test func narrowWidthsDropPartsFromRightToLeftKeepingScopeConditionAndAction() {
        let full = RunnerStatusLine.layout(forWidth: 1280, hasSparkline: true)
        #expect(full == .init(showsMemory: true, showsDecodeText: true, showsSparkline: true, showsReuse: true, showsSlots: true))

        // Drop 6 (slots)
        let noSlots = RunnerStatusLine.layout(forWidth: 1000, hasSparkline: true)
        #expect(noSlots == .init(showsMemory: true, showsDecodeText: true, showsSparkline: true, showsReuse: true, showsSlots: false))

        // Drop 5 (reuse)
        let noReuse = RunnerStatusLine.layout(forWidth: 860, hasSparkline: true)
        #expect(noReuse == .init(showsMemory: true, showsDecodeText: true, showsSparkline: true, showsReuse: false, showsSlots: false))

        // Drop 3 (memory)
        let noMemory = RunnerStatusLine.layout(forWidth: 740, hasSparkline: true)
        #expect(noMemory == .init(showsMemory: false, showsDecodeText: true, showsSparkline: true, showsReuse: false, showsSlots: false))

        // Drop sparkline (at 640 px minimum window width)
        let narrow = RunnerStatusLine.layout(forWidth: 640, hasSparkline: true)
        #expect(narrow == .init(showsMemory: false, showsDecodeText: true, showsSparkline: false, showsReuse: false, showsSlots: false))

        // Stepped fallback when long labels need one more step
        let minimal = RunnerStatusLine.steppedLayout(step: 5, hasSparkline: true)
        #expect(minimal == .init(showsMemory: false, showsDecodeText: false, showsSparkline: false, showsReuse: false, showsSlots: false))
    }

    @Test func passiveAndHiddenWindowsStartNothingWhileConnectedVisibleWindowWatchesAndActs() async {
        await #expect(processExitsWith: .success) {
            try await RunnerStatusLineTests().statusWatchLifecycleApart()
        }
    }

    @MainActor func statusWatchLifecycleApart() async throws {
        let home = try RunnerControlTests.folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }

        let socket = dir.appendingPathComponent("status.sock").path
        let callsFile = dir.appendingPathComponent("calls").path
        let program = home.appendingPathComponent("dojo")
        let helper = home.appendingPathComponent("dojo-runner")
        let script = """
        #!/bin/sh
        printf '%s\\n' "$*" >> "\(callsFile)"
        test "$*" = "ensure --json" || exit 2
        echo '{"schema":"dojo.runner.v1","ok":true,"result":{"socket":"\(socket)"}}'
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let record = home.appendingPathComponent(".dojo/runner-control/roles.json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: record)

        let roles = RunnerRoles(program: program, home: home.path)
        var updates: [RunnerStatusLine?] = []
        roles.onStatusLine = { updates.append($0) }

        // 1. Visible but unconnected: no helper calls, no timer, no supervisor start.
        roles.setStatusLineVisible(true)
        try await Task.sleep(nanoseconds: 350_000_000)
        let preCalls = (try? String(contentsOfFile: callsFile, encoding: .utf8)) ?? ""
        #expect(preCalls.isEmpty)
        #expect(roles.statusLine == nil)

        // 2. Hidden while connecting via resolve: no watch socket opened while hidden.
        roles.setStatusLineVisible(false)
        let arguments = ["python3", "-I", "-c", #"""
        import socket, sys, json, signal
        signal.alarm(15)
        server = socket.socket(socket.AF_UNIX)
        server.bind(sys.argv[1])
        server.listen()
        print('ready', flush=True)
        main, _ = server.accept()
        mf = main.makefile('rb')
        def ask(sock, f, op, result=None, params=None):
            m = json.loads(f.readline())
            assert (m['schema'], m['op'], m['params']) == ('dojo.runner.v1', op, params or {}), m
            if op != 'desktop.quit':
                v = dict(schema=m['schema'], id=m['id'], ok=True, result=result)
                sock.sendall((json.dumps(v) + '\n').encode())
        ask(main, mf, 'desktop.hello', {})
        ask(main, mf, 'role.resolve',
            dict(instance_id='i-1', url='http://127.0.0.1:9001', target=dict(model='Coder 7B'), effective_role='primary'),
            dict(harness='pi'))

        # Verify no second connection arrived while hidden.
        server.settimeout(0.35)
        try:
            extra, _ = server.accept()
            extra.close()
            raise AssertionError('unexpected watch while hidden')
        except socket.timeout:
            pass
        server.settimeout(8.0)

        # Now the window becomes visible and opens one read-only watch without machine topic.
        watch, _ = server.accept()
        wf = watch.makefile('rb')
        q = json.loads(wf.readline())
        assert q['op'] == 'watch', q
        assert q['params'] == {'topics': ['role', 'instance', 'endpoint', 'operation', 'telemetry', 'turn']}, q
        wid = q['id']
        first = dict(schema='dojo.runner.v1', id=wid, ok=True, result=dict(
            supervisor=dict(protocol=1),
            roles=dict(revision=1, roles=dict(primary=dict(profile_id='coder'))),
            instances=[dict(instance_id='i-1', name='coder', origin='managed', started_by='desktop',
                            state='serving', profile='coder', resident_model='Coder 7B')],
            endpoints=[], operations=[]))
        slots = dict(
            busy=dict(value=0, unit='slots', at='2026-12-18T12:00:00Z', source='runner_health', state='measured', reason=None),
            total=dict(value=2, unit='slots', at='2026-12-18T12:00:00Z', source='runner_capabilities', state='measured', reason=None))
        telem = dict(schema='dojo.runner.v1', id=wid, event='telemetry', seq=1, data=dict(
            instance_id='i-1', name='coder', condition=dict(code='idle', message='Ready'), slots=slots))
        payload = (json.dumps(first) + '\n' + json.dumps(telem) + '\n').encode()
        watch.sendall(payload[:47])
        watch.sendall(payload[47:])

        # Yield GPU arrives on main desktop socket.
        ask(main, mf, 'instance.pause', dict(operation_id='op-1', target='i-1', phase='done'), dict(instance_id='i-1'))
        paused_inst = dict(schema='dojo.runner.v1', id=wid, event='instance', seq=2, data=dict(
            instance_id='i-1', name='coder', origin='managed', started_by='desktop',
            state='stopped', profile='coder', resident_model=None, pause=dict(since='2026-12-18T12:01:00Z', method='stop')))
        paused_telem = dict(schema='dojo.runner.v1', id=wid, event='telemetry', seq=3, data=dict(
            instance_id='i-1', name='coder', condition=dict(code='paused', message='Paused'), slots=slots))
        watch.sendall((json.dumps(paused_inst) + '\n' + json.dumps(paused_telem) + '\n').encode())

        # Resume runs on a separate probe socket so pane activity never queues behind fit.
        probe, _ = server.accept()
        pf = probe.makefile('rb')
        ask(probe, pf, 'desktop.hello', {})
        ask(probe, pf, 'instance.resume', dict(operation_id='op-2', target='i-1', phase='loading'), dict(instance_id='i-1'))
        ask(probe, pf, 'desktop.quit')
        pf.close()
        probe.close()

        # Hiding the window closes the watch stream cleanly.
        assert wf.read(1) == b''
        wf.close()
        watch.close()
        ask(main, mf, 'desktop.quit')
        """#, socket]

        let mock = try TestProgram.start("/usr/bin/env", arguments, environment: ["PATH": "/usr/bin:/bin"])
        defer { mock.stop() }
        try #require(mock.output.availableData == Data("ready\n".utf8))

        let resolved = await roles.resolve(.pi, stillOpen: { true }, loading: { _ in })
        guard case .selected = resolved else {
            Issue.record("expected selected target")
            return
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(roles.statusLine == nil)

        // Show window: watch connects and publishes idle status line with Yield GPU.
        roles.setStatusLineVisible(true)
        let deadline = Date().addingTimeInterval(5)
        while roles.statusLine?.action?.kind != .yieldGPU, Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let idle = try #require(roles.statusLine)
        #expect(idle.scope == "Primary · Coder 7B")
        #expect(idle.condition == "Ready")
        #expect(roles.statusBadge?.label == "Running")
        let yieldAction = try #require(idle.action)
        #expect(yieldAction.kind == .yieldGPU)
        #expect(await roles.perform(yieldAction) == nil)

        while roles.statusLine?.action?.kind != .resume, Date() < deadline {
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        #expect(roles.statusBadge?.label == "Paused")
        let resumeAction = try #require(roles.statusLine?.action)
        #expect(resumeAction.kind == .resume)
        #expect(await roles.perform(resumeAction) == nil)

        // Hide window: watch socket closes and helper was still invoked only once.
        roles.setStatusLineVisible(false)
        try await Task.sleep(nanoseconds: 300_000_000)
        let allCalls = ((try? String(contentsOfFile: callsFile, encoding: .utf8)) ?? "").split(separator: "\n")
        #expect(allCalls == ["ensure --json"])
        #expect(!updates.isEmpty)
        #expect(roles.statusBadge == nil)

        roles.quit()
        _ = mock.output.readDataToEndOfFile()
        mock.outputEnded()
        #expect(mock.exitCode(timeout: .now() + 5) == 0)
    }
}
