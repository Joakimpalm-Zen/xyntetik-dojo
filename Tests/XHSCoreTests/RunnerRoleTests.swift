import Foundation
import Testing
@testable import XHSCore

@Suite struct RunnerRoleTests {
    @Test func onlyTheBoundInstanceAndAddressCanReleaseDelivery() throws {
        let local = RunnerRoles.Target(url: "http://127.0.0.1:9001/v1", model: "small", role: "primary", instance: "i")
        let attached = RunnerRoles.Target(url: local.url, model: local.model, role: local.role, instance: nil, endpoint: "e")
        var monitor = RunnerStatusState(id: "watch")
        func hold() -> String? { RunnerAvailability.hold(local, in: monitor.servers) }
        #expect(hold() != nil)
        #expect(RunnerAvailability.hold(attached, in: nil) == nil)
        func apply(_ fields: [String: Any]) throws {
            var frame = fields
            frame["schema"] = RunnerControl.schema
            frame["id"] = "watch"
            try monitor.receive(JSONSerialization.data(withJSONObject: frame))
        }
        try apply(["ok": true, "result": ["instances": []]])
        var item = ["instance_id": "another", "state": "serving", "url_here": "http://127.0.0.1:9001"]
        try apply(["event": "instance", "data": item])
        #expect(hold() != nil)
        item["instance_id"] = "i"
        for state in ["starting", "stopped", "failed", "serving", "loading", "unloaded"] {
            item["state"] = state
            try apply(["event": "instance", "data": item])
            #expect((hold() == nil) == ["serving", "loading", "unloaded"].contains(state))
        }
        try apply(["event": "removed", "data": ["object": "instance", "id": "i"]])
        #expect(hold() != nil)
    }

    @Test @MainActor func pauseRetainsMessagesAndDoesNotBlockAnExplicitReconnect() throws {
        let c = CompactTests()
        let r = c.rig(.deshi)
        r.bus.setSession("worker", "same")
        r.bus.runnerHold = { $0 == "worker" ? "Runner is paused" : nil }
        let receipt = r.send("first")
        #expect(receipt["delivered"] as? Bool == false)
        #expect((receipt["note"] as? String)?.contains("Runner is paused") == true)
        r.wait(3)
        #expect(r.io.written.isEmpty)
        #expect(r.bus.info("worker")?.queued == 1)
        #expect(r.bus.beginRunnerChange("worker", session: "same"))
        r.bus.runnerHold = nil
        r.wait(2)
        #expect(r.io.written.isEmpty)
        r.target = try #require(r.bus.finishRunnerChange("worker"))
        r.bus.setState("worker", .idle)
        r.wait(1)
        r.io.screen = c.deshi(r.io.typed)
        r.fire()
        #expect(r.enters == 1)
        #expect(r.recorded("deliver").count == 1)
    }

    @Test @MainActor func pauseHoldsAnOwedEnterWithoutOverwritingOwnerInput() {
        let c = CompactTests()
        for edit in [false, true] {
            let r = c.rig(.deshi)
            r.bus.setSession("worker", "same")
            r.send("go")
            r.io.screen = c.deshi(r.io.typed)
            r.bus.runnerHold = { _ in "Runner is paused" }
            r.fire()
            r.wait(2)
            #expect(r.enters == 0)
            #expect(!r.bus.beginRunnerChange("worker", session: "same"))
            if edit {
                r.bus.noteOwnerInput("worker", .text)
                r.io.screen = c.deshi("my draft")
            }
            r.bus.runnerHold = nil
            r.wait(3)
            #expect(r.enters == (edit ? 0 : 1))
            #expect(r.recorded("deliver").count == (edit ? 0 : 1))
        }
        let r = c.rig(.pi)
        r.bus.runnerHold = { _ in "Runner is paused" }
        #expect(c.compact(r) == 409)
        #expect(r.io.written.isEmpty)
    }

    @Test func onlyLocalControllerAddressesReachThePane() {
        for host in ["localhost", "127.0.0.1", "127.0.0.2", "[::1]"] {
            #expect(RunnerRoles.localAPI("http://\(host):8000/") == "http://\(host):8000/v1")
        }
        for address in ["example.org:8080", "127.example.org:9", "127.0.0.1:0", "127.0.0.1:88888",
                        "localhost:1/other", "localhost:1?query=x", "localhost:1@host", "[::]:9"] {
            #expect(RunnerRoles.localAPI("http://" + address) == nil)
        }
    }

    @Test func aRoleIsLocalToTheSelectedHarnessAndDiagnosticTextIsData() {
        for host in [nil, "host.example.org"] {
            for kind in [HarnessKind.pi, .deshi, .claude] {
                let plan = Launcher.plan(kind: kind, paneName: "sample", host: host, port: 7182, token: "",
                                         runnerModel: "small", loginShell: "/bin/sh", runnerRole: "helper")
                let expected = host == nil && kind.usesRunner ? "helper" : nil
                #expect(plan.environment["DOJO_RUNNER_ROLE"] == expected)
                #expect(!plan.args.joined().contains("DOJO_RUNNER_ROLE"))
            }
        }
        let old = ["DOJO_RUNNER_ROLE": "helper"]
        #expect(Launcher.paneEnvironment(from: old, adding: [:])["DOJO_RUNNER_ROLE"] == nil)
        let text = "a name with 'quotes' and $HOME"
        let report = Launcher.runnerRoleError(text)
        #expect(report.args.last == text)
        #expect(!report.args[1].contains(text))
    }

    @Test func onlyAnExplicitListReplacesADeadController() async {
        await #expect(processExitsWith: .success) { try await RunnerRoleTests().reconnectApart() }
    }

    @MainActor private func reconnectApart() async throws {
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let (program, _) = try RunnerControlTests.standIn("""
        test "$*" = "ensure --json" || exit 2
        echo ensure >> "\(dir.path)/calls"
        sleep 0.1
        echo '{"schema":"dojo.runner.v1","ok":true,"result":{"socket":"\(dir.path)/test"}}'
        """)
        let home = program.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: home) }
        let roles = RunnerRoles(program: program, home: home.path)
        defer { roles.quit() }
        let socket = dir.appendingPathComponent("test").path
        guard case .failure = await roles.listLocal(runningSocket: socket) else {
            Issue.record("The missing passive socket unexpectedly opened")
            return
        }
        let arguments = ["python3", "-I", "-c", #"""
        import socket, sys, json, signal
        signal.alarm(12)
        server = socket.socket(socket.AF_UNIX)
        server.bind(sys.argv[1])
        server.listen()
        print('ready', flush=True)
        def exchange(*steps):
            with server.accept()[0] as s, s.makefile('rb') as f:
                for op, value in steps:
                    m = json.loads(f.readline())
                    assert m['op'] == op
                    error = dict(message=value) if isinstance(value, str) else None
                    answer = dict(schema=m['schema'], id=m['id'], ok=not error,
                                  result=None if error else value, error=error)
                    s.sendall((json.dumps(answer)+'\n').encode())
        catalogue = [('status', {}), ('model.choices', dict(models=[], profiles=[], errors=[]))]
        # Both asynchronous readers and their out-of-order replies use one passive connection.
        with server.accept()[0] as s, s.makefile('rb') as f:
            def read(op):
                m = json.loads(f.readline())
                assert m['op'] == op, m
                return m['id']
            def frame(id, result=None, error=None):
                return (json.dumps(dict(schema='dojo.runner.v1',id=id,ok=not error,result=result,error=error))+'\n').encode()
            a, b = read('status'), read('status')
            s.sendall(frame(b,{}) + frame(a,{}))
            a, b = read('model.choices'), read('model.choices')
            s.sendall(frame(b,catalogue[-1][1]) + frame(a,catalogue[-1][1]))
            probe = read('fit.preview')
            with open(sys.argv[1] + '.started','w') as ready: ready.write('started')
            stop = json.loads(f.readline())
            assert stop['op'] == 'stream.end' and stop['params']['stream'] == probe, stop
            # A late reply for the cancelled request cannot satisfy the next request.
            s.sendall(frame(stop['id'],{}) + frame(probe,{}))
            s.sendall(frame(read('status'),error=dict(message='controller refused the request')))
        exchange(('status', {}), ('inventory.list', {}), catalogue[-1])
        """#, dir.appendingPathComponent("test").path]
        let mock = try TestProgram.start("/usr/bin/env", arguments, environment: ["PATH": "/usr/bin:/bin"])
        defer { mock.stop() }
        try #require(mock.output.availableData == Data("ready\n".utf8))
        func ensures() throws -> String { try String(contentsOf: dir.appendingPathComponent("calls"), encoding: .utf8) }
        async let first = roles.listLocal()
        async let second = roles.listLocal()
        guard case .success = await first, case .success = await second else { Issue.record("Initial lists failed"); return }
        let preview = Task { await roles.previewLocal(["path": "/test/example.gguf"]) }
        for _ in 0..<200 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent("test.started").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        preview.cancel()
        #expect(await preview.value == .failure("The question was given up."))
        let refusal = await roles.listLocal()
        #expect(refusal == .failure("controller refused the request"))
        #expect(try ensures() == "ensure\n")
        guard case .failure = await roles.listLocal(runningSocket: dir.appendingPathComponent("gone").path) else {
            Issue.record("A passive look started a controller")
            return
        }
        #expect(try ensures() == "ensure\n")
        guard case .success = await roles.listLocal(useEarlier: true) else { Issue.record("List after shutdown failed"); return }
        #expect(try ensures() == "ensure\nensure\n")
        _ = mock.output.readDataToEndOfFile()
        mock.outputEnded()
        #expect(mock.exitCode(timeout: .now() + 5) == 0)
    }

    @Test func theWindowOwnsOneConnectionAndWaitsForTheLoadedModel() async {
        // The socket stand-in has a deadline. An unrelated test can keep the
        // main actor busy longer than the entire lifetime of this server.
        await #expect(processExitsWith: .success) { try await RunnerRoleTests().windowConnectionApart() }
    }

    @MainActor func windowConnectionApart() async throws {
        let home = try RunnerControlTests.folder()
        defer { try? FileManager.default.removeItem(at: home) }
        let program = home.appendingPathComponent("dojo")
        let roles = RunnerRoles(program: program, home: home.path)
        @MainActor func resolve(_ kind: HarnessKind) async -> RunnerRoles.Choice {
            await roles.resolve(kind, stillOpen: { true }, loading: { _ in })
        }
        #expect(await resolve(.deshi) == .legacy)
        let record = home.appendingPathComponent(".dojo/runner-control/roles.json")
        try FileManager.default.createDirectory(at: record.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: record)
        if case .blocked = await resolve(.pi) {} else { Issue.record("no helper with configured roles must stop launch") }
        #expect(await resolve(.codex) == .legacy)

        // Keep the socket short even under a long build root. The helper prints only its path.
        let dir = URL(fileURLWithPath: "/tmp").appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appendingPathComponent("test").path
        let helper = home.appendingPathComponent("dojo-runner")
        let script = """
        #!/bin/sh
        test "$*" = "ensure --json" || exit 2
        echo '{"schema":"dojo.runner.v1","ok":true,"result":{"socket":"\(socket)"}}'
        """
        try Data(script.utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let arguments = ["python3", "-I", "-c", #"""
        import socket, sys, json, signal
        signal.alarm(12)
        server = socket.socket(socket.AF_UNIX)
        server.bind(sys.argv[1])
        server.listen()
        print('ready', flush=True)
        s, _ = server.accept()
        f = s.makefile('rb')
        def ask(op, result=None, params=None, error=None):
            m = json.loads(f.readline())
            assert (m['schema'],m['op'],m['params']) == ('dojo.runner.v1',op,params or {})
            if op != 'desktop.quit':
                v = dict(schema=m['schema'],id=m['id'],ok=not error,result=result,error=error)
                s.sendall((json.dumps(v)+'\n').encode())
        ask('desktop.hello', {})
        ask('role.resolve', dict(wait='load'), dict(harness='pi'))
        ask('operation.get', dict(phase='loading'), dict(operation_id='load'))
        ask('operation.get', dict(phase='done'), dict(operation_id='load'))
        ask('role.resolve', dict(instance_id='i-1',url='http://127.0.0.1:9001',target=dict(model='small'),effective_role='primary'),dict(harness='pi'))
        pane = dict(pane_id='stable', pane_name='active', harness='pi', role='primary', instance_id='i-1', busy=True)
        ask('pane.use',{},pane)
        w = s
        watch = json.loads(f.readline())
        assert watch['op']=='watch' and watch['params']=={'topics':['instance']}
        def send_watch(**kw):
            w.sendall((json.dumps(dict(schema=watch['schema'],id=watch['id'],**kw))+'\n').encode())
        live = dict(state='serving',instance_id='i-1',url_here='http://127.0.0.1:9001')
        send_watch(ok=True,result=dict(instances=[dict(live,pause={'since':'now'})]))
        ask('turn.report',{},dict(pane_id='stable',request_id='sample',context_tokens=1024))
        send_watch(event='instance',data=dict(live,url_here='http://127.0.0.1:9002'))
        ask('pane.use',{},dict(pane,pane_name='renamed',busy=False))
        send_watch(event='instance',data=live)
        for index, (tools, size) in enumerate([('none', 4096), ('first',4096), ('first',2048), ('first',2048), ('first',2048)]):
            target = dict(model='new',context=size,tool_protocol=tools)
            if index == 4:
                ask('pane.use',{},dict(pane,pane_name='renamed',busy=True))
                ask('pane.use',{},dict(pane,pane_name='renamed',busy=False))
            ask('role.resolve',dict(instance_id='i-2',url='http://127.0.0.1:9002',target=target,effective_role='helper'),dict(harness='pi'))
        second = dict(pane, pane_id='second', pane_name='second', harness='deshi', busy=False)
        ask('pane.use',{},second)
        def resolve(harness):
            ask('role.resolve',dict(instance_id='i-2',url='http://127.0.0.1:9002',target=target,effective_role='helper'),dict(harness=harness))
        resolve('pi')
        resolve('deshi')
        ask('pane.use',{},dict(pane,pane_name='renamed',busy=True))
        ask('pane.use',{},dict(pane,pane_name='renamed',busy=False))
        resolve('pi')
        ask('pane.use',{},dict(pane,pane_name='renamed',busy=False,role='helper',instance_id='i-2'))
        ask('pane.release',{},dict(pane_id='second'))
        ask('pane.release',{},dict(pane_id='stable'))
        ask('stream.end',{},dict(stream=watch['id']))
        ask('role.resolve',params=dict(harness='deshi'),error=dict(message='Helper is paused'))
        def switch_menu(ops, who='desktop'):
            choices = dict(roles=dict(primary=dict(profile_id='saved')), revision=5)
            old = dict(instance_id='i-1', origin='managed', profile='saved', name='coder', state='serving', started_by=who,
                       started_at='2026-01-01T10:00:00Z', busy_panes=['other-window'], bound_panes=['idle-pane', 'other-window'])
            ask('status', dict(roles=choices,instances=[old],operations=ops))
            ask('profile.list', dict(profiles=[dict(profile_id='saved',revision=1), dict(profile_id='large',revision=7)]))
        switch_menu([], 'cli')
        switch_menu([])
        switch_menu([])
        ask('role.switch', dict(operation_id='switch-1',phase='waiting',target='primary'),
            dict(role='primary',base_revision=5,instance_id='i-1',profile_id='large',profile_revision=7,
                 previous_started_at='2026-01-01T10:00:00Z'))
        pending = dict(operation_id='switch-1',kind='switch',target='primary',phase='waiting',waiting_for=['desk'])
        switch_menu([pending])
        ask('operation.cancel',dict(operation_id='switch-1'),dict(operation_id='switch-1'))
        switch_menu([dict(pending,phase='cancelled')])
        def failed_switch(**outcome):
            problem = dict(message='load failed',details={'switch':outcome})
            switch_menu([dict(pending,phase='failed',waiting_for=[],error=problem)])
        failed_switch(rollback='restored')
        failed_switch(rollback='failed',restore_error=dict(message='previous port in use'))
        failed_switch(rollback='failed',cleanup_error=dict(message='stop timed out'))
        switch_menu([dict(pending, phase='done', waiting_for=[], result=dict(
            role='primary', to=dict(profile_id='large', instance_id='i-2', profile_revision=7), rollback=None))])
        def previous(panes, phase=None):
            old = dict(instance_id='i-1', origin='managed', profile='saved', name='coder', state='serving',
                       started_by='desktop', displaced_since='2026-01-01T10:00:00Z', bound_panes=panes)
            ops = []
            if phase:
                old['operation_id'] = 'retire-1'
                ops.append(dict(operation_id='retire-1', kind='stop', phase=phase, target='i-1'))
            ask('status', dict(roles=dict(roles={},revision=6),instances=[old],operations=ops))
            ask('profile.list', dict(profiles=[]))
        previous(['idle-pane'])
        previous([])
        previous([], 'queued')
        previous([], 'draining')
        facts = dict(instance_id='i-1', origin='managed', profile='saved', name='coder', state='serving',
                     started_by='desktop', started_at='first', asked=dict(source='profile',context=8192,slots=2,kv='q8',gpu='auto'))
        ask('status', dict(instances=[facts]))
        ask('profile.list', dict(profiles=[]))
        effective = dict(started_at='first',context=4096,slots=2,gpu_layers=22,layers=40,threads=8,kv='q8',
                         device='Example device',draft=dict(requested=True,active=False),batching=dict(engaged=False),
                         template='example',tool_protocol='xml',sampling=dict(temperature=0.6),provenance='done')
        ask('status',dict(instances=[dict(facts,effective=effective,
            differences=[dict(field='context',asked=8192,effective=4096,severity='warning',reason='limited by available memory')],
            artifact=dict(sha256_state='hashing',sha256='unready',check='none'))]))
        ask('status',dict(instances=[dict(facts,started_at='second')]))
        def menu(paused):
            local = dict(instance_id='i-1', name='coder', state='stopped' if paused else 'serving', started_by='cli',
                         pause=dict(release=dict(message='Memory released')) if paused else None)
            if not paused: local['restart_needed'] = ['version']
            roles = dict(roles=dict(primary=dict(profile_id='saved')), revision=5)
            endpoint = dict(endpoint_id='e-1',name='external')
            override = dict(state='saved' if paused else 'active', file='/model.gguf', args=['-c','16384'], env_names=['THREADS'])
            local['override'] = dict(file='/before.gguf')
            ask('status', dict(roles=roles, local_override=override, instances=[local], endpoints=[endpoint], operations=[]))
            ask('profile.list', dict(profiles=[dict(profile_id='saved',revision=1)]))
        menu(False)
        ask('turn.list', dict(turns=[]),dict(instance_id='i-1',limit=60))
        ask('event.list', dict(events=[]),dict(instance_id='i-1',limit=200))
        ask('instance.pause', dict(operation_id='op-1',target='i-1',phase='queued'),dict(instance_id='i-1'))
        menu(True)
        def probe(op, params, value):
            ask(op, value, params)
            menu(True)
        probe('inventory.list',{},dict(models=[dict(path='/test/example.gguf',size_bytes=1073741824,
                                                    complete=False,used_by=['saved'])]))
        probe('fit.check',dict(profile_id='saved'),dict(answer='incomplete',missing=[dict(message='missing file')]))
        probe('fit.check',dict(profile_id='saved'),dict(answer='partial_gpu',layers=12,gpu_layers=7,context=8192,kv_format='f16',question=dict(kv='q8')))
        query = dict(model='example/sample:Q4',context=8192,kv='q8',gpu=7,slots=2)
        accepted = dict(model=query['model'],revision='b'*40,files=['one.gguf','two.gguf'])
        probe('fit.check',query,dict(answer='incomplete',question=query,missing=[dict(message='No revision')]))
        probe('fit.check',query,dict(answer='does_not_fit',source='header',question=accepted,
                                     header_bytes=1000,download_bytes=80000,free_disk_bytes=70000,disk_short=True))
        ask('model.pull',dict(operation_id='op-download',phase='queued'),accepted)
        def job(phase, **data):
            return dict(kind='pull',operation_id='op-download',target=query['model'],phase=phase,**data)
        ask('status',dict(instances=[],operations=[
            job('done',result=dict(check='size_only',revision='b'*40,path='/cache/one.gguf')),
            job('failed',error=dict(message='Different content',code='model_changed')),
            job('fetching',progress=dict(done_bytes=100,total_bytes=200))]))
        ask('profile.list',dict(profiles=[]))
        installed = dict(version='1.25.0',binary_checks=['release_sums'])
        offer = dict(version='1.26.0',size_bytes=37128760)
        probe('version.list',{},dict(versions=[installed],offers=[offer],selected='path'))
        probe('version.check',{},dict(version='1.27.0',installed=False))
        ask('version.install',dict(operation_id='install-1',kind='install',target='1.26.0',phase='queued'),dict(version='1.26.0'))
        menu(True)
        probe('version.select',dict(version='1.25.0'),dict(versions=[installed],offers=[offer],selected='1.25.0'))
        # A failed probe must not also disconnect the pane activity stream.
        ask('fit.check', params=dict(profile_id='saved'), error=dict(message='Cannot confirm fit'))
        ask('role.set',params=dict(role='helper',endpoint_id='e-1',base_revision=5),error=dict(message='roles changed'))
        ask('desktop.quit')
        """#, socket]
        let mock = try TestProgram.start("/usr/bin/env", arguments, environment: ["PATH": "/usr/bin:/bin"])
        defer { mock.stop() }
        try #require(mock.output.availableData == Data("ready\n".utf8))
        try FileManager.default.removeItem(at: record)
        let local = home.appendingPathComponent(".dojo/runner/local")
        try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("file=/model.gguf".utf8).write(to: local)
        let found = await resolve(.pi)
        #expect(found == .selected(.init(url: "http://127.0.0.1:9001/v1", model: "small", role: "primary", instance: "i-1")))
        guard case .selected(let target) = found else { return }
        let binding = RunnerRoles.Binding(id: "stable", name: "active", kind: .pi, target: target, busy: true)
        let bus = Bus()
        roles.protectDelivery(on: bus)
        @MainActor func status(_ name: String, _ expected: String?) async throws {
            let until = ContinuousClock.now + .seconds(3)
            while bus.runnerHold?(name) != expected, ContinuousClock.now < until {
                try await Task.sleep(for: .milliseconds(10))
            }
            try #require(bus.runnerHold?(name) == expected)
        }
        roles.activity([binding])
        try await status("active", "Runner is paused")
        let report = try #require(RunnerTurn.filtered(["pane_id": "spoof", "request_id": "sample", "context_tokens": 1024]))
        roles.report(report, from: "absent")
        roles.report(report, from: "active")
        try await status("active", "Runner moved, reconnect the pane")
        roles.activity([binding])
        roles.activity([.init(id: "stable", name: "renamed", kind: .pi, target: target, busy: false)])
        try await status("renamed", nil)
        #expect(bus.runnerHold?("active") == nil)
        var moved: [Int] = []
        var session = "initial"
        roles.sessionForReview = { _ in session }
        roles.reopen = { pane, target in
            guard pane.id == "stable", pane.name == "renamed", let size = target.context else { return false }
            moved.append(size)
            return true
        }
        let preview = RunnerRoles.Control("Review", "preview", ["id": "stable"])
        let unsupported = await roles.manage(preview)
        #expect(unsupported.first?.title.contains("does not support tools") == true)
        let proposed = await roles.manage(preview)
        let action = try #require(proposed.first?.actions.last)
        #expect(proposed.first?.title.contains("4096") == true)
        let changed = await roles.manage(action)
        #expect(changed.first?.title.contains("2048") == true)
        #expect(moved.isEmpty)
        let firstSession = try #require(changed.first?.actions.last)
        session = "other"
        let replacement = await roles.manage(firstSession)
        #expect(moved.isEmpty)
        #expect(replacement.first?.title.contains("changed") == true)
        let accept = try #require(replacement.first?.actions.last)
        let busyBinding = RunnerRoles.Binding(id: "stable", name: "renamed", kind: .pi, target: target, busy: true)
        roles.activity([busyBinding])
        #expect(roles.waitingForTurn(accept))
        let work = Task { await roles.manage(accept) }
        await Task.yield()
        #expect(moved.isEmpty)
        roles.activity([.init(id: "stable", name: "renamed", kind: .pi, target: target, busy: false)])
        _ = await work.value
        #expect(moved == [2048])

        let first = RunnerRoles.Binding(id: "stable", name: "renamed", kind: .pi, target: target, busy: false)
        let second = RunnerRoles.Binding(id: "second", name: "second", kind: .deshi, target: target, busy: false)
        roles.activity([first, second])
        let previewAll = RunnerRoles.Control("Review all", "previewAll", ["role": "primary"])
        let reviewedPanes = await roles.manage(previewAll)
        #expect(reviewedPanes.filter { $0.title.contains("2048") }.count == 2)
        let moveAll = try #require(reviewedPanes.flatMap(\.actions).first { $0.op == "moveAll" })
        var secondSession = session
        roles.sessionForReview = { $0.id == "second" ? secondSession : session }
        secondSession = "replaced"
        roles.reopen = { pane, target in
            guard pane.id == first.id else { Issue.record("The second session changed."); return false }
            moved.append(target.context ?? 0)
            roles.activity([.init(id: pane.id, name: pane.name, kind: pane.kind, target: target, busy: false), second])
            return true
        }
        roles.activity([busyBinding, second])
        #expect(roles.waitingForTurn(moveAll))
        let batch = Task { await roles.manage(moveAll) }
        await Task.yield()
        #expect(moved == [2048])
        roles.activity([first, second])
        let receipt = await batch.value
        #expect(receipt.contains { $0.title.contains("renamed") && $0.title.contains("Reconnected") })
        #expect(receipt.contains { $0.title.contains("second") && $0.title.contains("changed") })
        #expect(moved == [2048, 2048])
        _ = await roles.manage(moveAll)
        #expect(moved == [2048, 2048])
        roles.reopen = nil
        roles.activity([.init(id: first.id, name: first.name, kind: .pi, target: .init(url: "http://127.0.0.1:9002/v1", model: "new", role: "helper", instance: "i-2", context: 2048, tools: "first"), busy: false)])
        roles.activity([])
        #expect(await resolve(.deshi) == .blocked("Helper is paused"))
        let terminal = await roles.manage(nil)
        #expect(!terminal.flatMap(\.actions).contains { $0.op == "reviewSwitch" })
        let switchMenu = await roles.manage(nil)
        let choose = try #require(switchMenu.flatMap(\.actions).first { $0.op == "reviewSwitch" })
        let reviewSwitch = await roles.manage(choose)
        let destination = try #require(reviewSwitch.flatMap(\.actions).first { $0.op == "confirmSwitch" })
        let warning = await roles.manage(destination)
        #expect(warning.contains { $0.title.contains("saved") && $0.title.contains("large") })
        #expect(warning.contains { $0.title.contains("other-window") })
        #expect(warning.contains { $0.title.contains("idle-pane") })
        #expect(warning.filter { $0.title.contains("other-window") }.count == 1)
        let confirmSwitch = try #require(warning.flatMap(\.actions).first { $0.op == "role.switch" })
        let pending = await roles.manage(confirmSwitch)
        let waiting = try #require(pending.first { $0.title.contains("waiting") && $0.title.contains("desk") })
        let cancelSwitch = try #require(waiting.actions.first { $0.op == "operation.cancel" })
        let cancelled = await roles.manage(cancelSwitch)
        #expect(cancelled.contains { $0.title.contains("cancelled") })
        let restored = await roles.manage(nil)
        #expect(restored.contains { $0.title.contains("previous server was restored") })
        let failedRestore = await roles.manage(nil)
        #expect(failedRestore.contains { $0.title.contains("could not restore") })
        #expect(failedRestore.contains { $0.title.contains("previous port in use") })
        let cleanup = await roles.manage(nil)
        #expect(cleanup.contains { $0.title.contains("new server may still be running") })
        #expect(cleanup.contains { $0.title.contains("stop timed out") })
        let switched = await roles.manage(nil)
        #expect(switched.contains { $0.title.contains("Review reconnect") })
        #expect(!switched.flatMap(\.actions).contains { $0.op == "operation.cancel" })
        let displaced = await roles.manage(nil)
        #expect(displaced.contains { $0.title.contains("coder") && $0.title.contains("idle-pane") })
        let quiet = await roles.manage(nil)
        #expect(quiet.contains { $0.title.contains("coder") && $0.title.contains("stop after") })
        let queuedStop = await roles.manage(nil)
        #expect(!queuedStop.flatMap(\.actions).contains { $0.op == "operation.cancel" })
        #expect(!queuedStop.contains { $0.title.contains("Cancelling") })
        let retiring = await roles.manage(nil)
        #expect(retiring.contains { $0.title.contains("Cancelling") && $0.title.contains("running") })
        #expect(retiring.flatMap(\.actions).contains { $0.op == "operation.cancel" && $0.params["operation_id"] == "retire-1" })
        let loaded = await roles.manage(nil)
        let settings = try #require(loaded.flatMap(\.actions).first { $0.op == "settings" })
        let facts = await roles.manage(settings)
        #expect(facts.contains { $0.title.contains("limited by available memory") })
        let settingsRows = facts.filter { $0.comparison != nil && $0.comparison?.heading != true }
        #expect(settingsRows.first?.title == "Context")
        #expect(settingsRows.first?.comparison?.requested == "8192")
        #expect(settingsRows.first?.comparison?.loaded == "4096")
        #expect(settingsRows.first { $0.title == "GPU layers" }?.comparison?.loaded == "22 of 40")
        #expect(settingsRows.first { $0.title == "Drafting" }?.comparison?.loaded == "No")
        #expect(facts.contains { $0.title.contains("Computing SHA-256") })
        #expect(!facts.contains { $0.title.contains("unready") })
        let restarted = await roles.manage(settings)
        #expect(restarted.contains { $0.title.contains("changed") })
        let menu = await roles.manage(nil)
        #expect(!menu.contains { $0.title.contains("stop after") })
        #expect(menu.contains { $0.title == "Restart to use the selected Runner version." })
        #expect(menu.contains { $0.title.contains("Local override active") && $0.title.contains("Primary") })
        #expect(menu.contains { $0.title.contains("/model.gguf") })
        #expect(menu.contains { $0.title.contains("-c 16384") })
        #expect(menu.contains { $0.title.contains("THREADS") })
        #expect(menu.contains { $0.title.contains("/before.gguf") })
        #expect(menu.flatMap(\.actions).contains { $0.op == "override.off" })
        let start = try #require(menu.first?.actions.first)
        #expect(start.op == "role.resolve" && start.revision == 5)
        let active = try #require(menu.first { $0.title.hasPrefix("coder · serving") })
        let pause = try #require(active.actions.first { $0.title == "Pause when idle" })
        let history = try #require(menu.flatMap(\.actions).first { $0.op == "history" && $0.params["instance_id"] == "i-1" })
        let rows = await roles.manage(history)
        #expect(rows.contains { $0.title == "No completed turns." })
        let after = await roles.manage(pause)
        #expect(after.contains { $0.title == "Memory released" })
        #expect(after.flatMap(\.actions).contains { $0.op == "override.on" })
        #expect(after.first { $0.title.hasPrefix("coder · paused") }?.actions.map(\.title) == ["Resume server"])
        let external = try #require(after.first { $0.title.hasPrefix("external ·") })
        #expect(external.actions.map(\.title) == ["Use for Primary", "Use for Helper"])
        let useHelper = try #require(external.actions.last)
        let cache = try #require(after.flatMap(\.actions).first { $0.op == "inventory.list" })
        let modelList = await roles.manage(cache)
        #expect(modelList.contains { $0.title == "example.gguf · 1.00 GiB · incomplete · used by saved" })
        let check = try #require(after.flatMap(\.actions).first { $0.op == "fit.check" })
        let missing = await roles.manage(check)
        #expect(missing.first?.title == "saved · Incomplete estimate")
        #expect(missing.contains { $0.title == "missing file" })
        let partial = await roles.manage(check)
        #expect(partial.first?.title.contains("7 of 12 layers on GPU") == true)
        #expect(partial.contains { $0.title.contains("40480") && $0.title.contains("Pi") })
        #expect(partial.contains { $0.title == "Runner estimated memory for KV f16. You requested q8." })
        let hub = try #require(after.flatMap(\.actions).first { $0.op == "hubForm" })
        let editor = await roles.manage(hub)
        let submit = try #require(editor.first?.actions.first)
        let form = try #require(editor.first?.form?.filled(["model": "example/sample:Q4", "context": "8192",
                                                            "kv": "q8", "gpu": "7", "slots": "2"]))
        let incomplete = await roles.manage(submit, form: form)
        #expect(incomplete.contains { $0.form == form })
        #expect(!incomplete.flatMap(\.actions).contains { $0.op == "model.pull" })
        let estimate = await roles.manage(submit, form: form)
        #expect(estimate.contains { $0.title.contains("Not enough free space") })
        #expect(!estimate.flatMap(\.actions).contains { $0.op == "model.pull" })
        let review = try #require(estimate.flatMap(\.actions).first { $0.op == "reviewPull" })
        let confirmation = await roles.manage(review)
        let download = try #require(confirmation.flatMap(\.actions).first { $0.title == "Download anyway" })
        let outcomes = await roles.manage(download)
        #expect(outcomes.contains { $0.title.hasPrefix("Unverified download") && $0.actions.isEmpty })
        #expect(outcomes.contains { $0.title.hasPrefix("Selection changed") && $0.actions.first?.op == "hubForm" })
        #expect(outcomes.contains { $0.title.contains("100 of 200 bytes") && $0.actions.first?.op == "operation.cancel" })
        let list = try #require(after.flatMap(\.actions).first { $0.op == "version.list" })
        let versions = await roles.manage(list)
        #expect(versions.contains { $0.title.contains("1.26.0") && $0.title.contains("35.4 MiB") })
        #expect(versions.contains { $0.title.contains("1.25.0") && $0.title.contains("release checksum only") })
        let install = try #require(versions.flatMap(\.actions).first { $0.op == "version.install" })
        let latest = try #require(versions.flatMap(\.actions).first { $0.op == "version.check" })
        let update = await roles.manage(latest)
        #expect(update.first?.title.contains("no built-in digest") == true)
        let installing = await roles.manage(install)
        #expect(installing.first?.title.contains("install-1") == true)
        let select = try #require(versions.flatMap(\.actions).first { $0.op == "version.select" && $0.params["version"] == "1.25.0" })
        let selected = await roles.manage(select)
        #expect(selected.first?.title.contains("Selected 1.25.0") == true)
        let lost = await roles.manage(check)
        #expect(lost.first?.title.contains("Cannot confirm") == true)
        let refused = await roles.manage(useHelper)
        #expect(refused.map(\.title) == ["roles changed"])
        roles.quit()
        _ = mock.output.readDataToEndOfFile()
        mock.outputEnded()
        #expect(mock.exitCode(timeout: .now() + 5) == 0)
    }
    @Test func downloadsBindTheReviewedFilesAndNeverStartAnything() throws {
        let form = RunnerProfileForm(hubModel: "org/sample")
        #expect(throws: RunnerProfileForm.Invalid.self) { try form.request(["model": "https://example.org/sample"]) }
        #expect(throws: RunnerProfileForm.Invalid.self) { try form.request(["slots": "0"]) }
        let profile = try JSONDecoder().decode(RunnerDownload.Selection.self, from: Data(#"{"revision":7}"#.utf8))
        #expect(profile.accepted(for: "org/sample") == nil)
        let revision = String(repeating: "a", count: 40)
        let model = RunnerDownload(model: "org/sample", revision: revision, files: ["sample.gguf"])
        let selection = try JSONDecoder().decode(RunnerDownload.Selection.self, from: JSONEncoder().encode(model))
        #expect(selection.accepted(for: "org/changed") == nil)
        #expect(selection.accepted(for: model.model) == model)
        for answer in ["unknown", "incomplete", "pages", "fits"] {
            let actions = model.rows(answer: answer, diskShort: false).flatMap(\.actions)
            #expect(actions.map(\.op) == ["model.pull"])
            #expect(actions.first?.download == model)
        }
        let receipt = RunnerDownload.Receipt(check: "sha256", path: "/cache/sample.gguf", revision: revision)
        #expect(receipt.row().actions.map(\.op) == ["newProfile"])
        #expect(receipt.row().actions.first?.params["path"] == receipt.path)
    }

    @Test func anOptionCheckAppliesOnlyToTheDraftItSaw() throws {
        var draft = RunnerProfileForm(path: "/tmp/example.gguf").filled(["id": "test", "gpu": "off"])
        let cpu = "server.cpu_moe"
        let results = ["server.gpu", cpu].map {
            RunnerProfileForm.Availability(field: $0, available: "no", reason: "Unavailable", choices: nil)
        }
        let payload = try draft.optionsRequest()
        let input = try #require(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        #expect(input.count == 1 && input["profile"] != nil)
        draft.checked(results)
        #expect(!draft.visibleFields.contains { $0.key == cpu })
        draft.page = 1
        #expect(draft.visibleFields.first { $0.key == cpu }?.disabledReason == "Unavailable")
        #expect(draft.visibleFields.first { $0.key == "gpu" }?.disabledReason == nil)
        #expect(draft.filled(["gpu": "off"]) == draft)
        let changed = draft.filled(["gpu": "auto"])
        #expect(changed.visibleFields.allSatisfy { $0.disabledReason == nil })
    }

    @Test func controllerFieldSelectsThePageEvenForNestedProfileErrors() {
        var form = RunnerProfileForm()
        form.reveal("server.draft.path")
        #expect(form.page == 3)
        form.reveal("server.adapters")
        #expect(form.page == 2)
        form.reveal("server.gpu.layers")
        #expect(form.page == 1)
        form.reveal("server.idle_unload_s")
        #expect(form.page == 0)
    }

    @Test func advancedProfileSettingsSurviveEditingAndCanBeCleared() throws {
        let form = RunnerProfileForm(path: "/tmp/example.gguf")
        var input = ["id": "test", "context": "auto", "server.cpu_moe": "auto",
                     "server.reasoning.budget_tokens": "0", "server.reasoning.temperature": "0.75",
                     "server.reasoning.loop_guard": "yes", "server.draft.source": "lookup",
                     "server.draft.k": "8", "server.lora.path": "/tmp/style.gguf",
                     "server.lora.scale": "0.5", "limits.reserve_vram_pct": "15", "limits.vram_priority": "-7",
                     "trust.require_signed": "yes", "trust.public_key": "/tmp/key.pem",
                     "request_defaults.enable_thinking": "no", "request_defaults.confirm_below": "0.3"]
        func profile(_ data: Data) throws -> [String: Any] {
            let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try #require(body["profile"] as? [String: Any])
        }
        var doc = try profile(form.request(input))
        let server = try #require(doc["server"] as? [String: Any])
        #expect(server["context"] as? [String: String] == ["mode": "auto"])
        #expect(server["cpu_moe"] as? String == "auto")
        #expect((server["reasoning"] as? [String: Any])?["budget_tokens"] as? Int == 0)
        #expect((doc["request_defaults"] as? [String: Any])?["enable_thinking"] as? Bool == false)
        doc["revision"] = 9
        let edit = try RunnerProfileForm(document: JSONSerialization.data(withJSONObject: doc))
        let roundTrip = try JSONSerialization.data(withJSONObject: profile(edit.request()), options: .sortedKeys)
        let expected = try JSONSerialization.data(withJSONObject: doc, options: .sortedKeys)
        #expect(String(decoding: roundTrip, as: UTF8.self) == String(decoding: expected, as: UTF8.self))
        let changed = try profile(edit.request(["server.lora.path": "", "server.lora.scale": ""]))
        #expect((changed["server"] as? [String: Any])?["lora"] == nil)
        // Preserve the draft for the controller's field-specific validation, including
        // new options a later controller understands. Only conversion errors stop here.
        for (key, value) in [("slots", "17"), ("limits.reserve_vram_pct", "101"), ("server.draft.k", "16"),
                             ("kv", "future"), ("server.draft.source", "future"), ("server.lora.scale", "1e50"),
                             ("gpu", "off"), ("trust.public_key", "")] {
            var draft = input
            draft[key] = value
            _ = try form.filled(draft).optionsRequest()
        }
        for (key, bad) in [("slots", "many"), ("server.reasoning.temperature", "nan"),
                           ("server.draft.k", "1.5"), ("server.lora.path", "relative")] {
            var invalid = input
            invalid[key] = bad
            #expect(throws: RunnerProfileForm.Invalid.self) { try form.request(invalid) }
        }
        input = ["id": "alt", "gpu": "off", "adapter0": "style=/tmp/with space.gguf"]
        var alt = try profile(form.request(input))
        alt["revision"] = 1
        let more = try RunnerProfileForm(document: JSONSerialization.data(withJSONObject: alt))
        _ = try more.request(["adapter1": "style=/tmp/second.gguf"])
        let values = try #require(alt["server"] as? [String: Any])
        #expect(values["adapters"] as? [[String: String]] == [["name": "style", "path": "/tmp/with space.gguf"]])
    }

    @Test func profileEditsKeepOtherFieldsAndRequireTheDisplayedRevision() throws {
        let doc = Data(#"{"schema":"dojo.runner.profile.v1","profile_id":"code","revision":4,"model":{"path":"/tmp/my model.gguf","source":"local"},"min_runner":"1.0.0","server":{"slots":1,"kv":"f16","context":{"mode":"fixed","tokens":4096}}}"#.utf8)
        let form = try RunnerProfileForm(document: doc)
        #expect(form.fields.first(where: { $0.key == "context" })?.value == "4096")
        let saved = try form.request(["context": "", "kv": "q8", "gpu": "12", "id": "other", "path": "/elsewhere"])
        let json = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        #expect(json["base_revision"] as? Int == 4)
        let profile = try #require(json["profile"] as? [String: Any])
        #expect(profile["min_runner"] as? String == "1.0.0")
        #expect(profile["profile_id"] as? String == "code")
        #expect((profile["model"] as? [String: String]) == ["path": "/tmp/my model.gguf", "source": "local"])
        let server = try #require(profile["server"] as? [String: Any])
        #expect(server["context"] == nil)
        #expect(server["kv"] as? String == "q8")
        #expect((server["gpu"] as? [String: Any])?["layers"] as? Int == 12)
        _ = try form.request(["slots": "2", "idle": "30"])
        #expect(throws: Error.self) { try form.request(["context": "-1"]) }
        let fresh = RunnerProfileForm(path: "/tmp/example.gguf")
        #expect(throws: Error.self) { try fresh.request(["id": "../outside"]) }
        #expect(throws: Error.self) { try fresh.request(["id": "new", "path": "relative"]) }
        let create = try fresh.request(["id": "new"])
        let params = try #require(JSONSerialization.jsonObject(with: create) as? [String: Any])
        #expect(params["base_revision"] == nil)
        let value = try #require(params["profile"] as? [String: Any])
        #expect((value["model"] as? [String: String])?["path"] == "/tmp/example.gguf")
        #expect((value["server"] as? [String: Any])?["slots"] as? Int == 1)
    }

    @Test @MainActor func onlyLocalHarnessMeasurementsLeaveTheBus() throws {
        let r = PromptHookLostTests.Rig(kind: .pi)
        var reports: [Data] = []
        r.bus.onRunnerTurn = { name, data in
            #expect(name == "worker")
            reports.append(data)
        }
        let remote = r.bus.add(name: "away", kind: .pi, host: "example.org", io: MockIO())
        func send(_ token: String, _ id: String) -> Int {
            let fields: [String: Any] = ["request_id": id, "pane_id": "foreign", "prompt": "private",
                "runner_telemetry": ["timing": ["prefill_tokens": 20, "content": "private"], "unknown": "private"]]
            return r.bus.handle(path: "/hook", token: token, body: body(["hook_event_name":"RunnerTurn", "turn": fields])).status
        }
        #expect(send(r.sender, "test") == 403)
        #expect(send(remote, "test") == 403)
        #expect(send(r.target, "bad id") == 400)
        #expect(send(r.target, "test") == 200)
        #expect(reports.count == 1)
        let data = try #require(reports.first)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("private") && !text.contains("foreign"))
        #expect(try JSONDecoder().decode(RunnerTurn.self, from: data).runner_telemetry?.timing?.prefill_tokens == 20)
    }

    @Test @MainActor func aTurnKeepsCorrelationAndOnlySafeFieldNames() throws {
        let r = PromptHookLostTests.Rig(kind: .pi)
        var reports: [Data] = []
        r.bus.onRunnerTurn = { _, data in reports.append(data) }
        let fields = ["synthesized": ["/items/0/name", "/items/" + r.target, "/raw text"], "completed": ["/items/0/note"]]
        let payload: [String: Any] = ["request_id": "test", "run_id": "run-1", "session_id": "s_2",
            "runner_telemetry": ["context": ["id": "pinned", "tokens": 300, "content": "private"],
                                 "closure": ["fields": fields, "content": "private"]]]
        #expect(r.bus.handle(path: "/hook", token: r.target, body: body(["hook_event_name":"RunnerTurn", "turn": payload])).status == 200)
        let data = try #require(reports.first)
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("private") && !text.contains(r.target))
        let sent = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(sent["run_id"] as? String == "run-1")
        #expect(sent["session_id"] as? String == "s_2")
        let engine = try #require(sent["runner_telemetry"] as? [String: Any])
        #expect((engine["context"] as? [String: Any])?["tokens"] as? Int == 300)
        let closure = try #require(engine["closure"] as? [String: Any])
        let paths = try #require(closure["fields"] as? [String: [String]])
        #expect(paths["synthesized"] == ["/items/0/name"])
        #expect(paths["completed"] == ["/items/0/note"])
    }

    @Test @MainActor func aReconnectProtectsTheOwnerDraftAndMessagesDuringRelaunch() throws {
        let r = CompactTests().rig(.deshi)
        r.bus.setSession("worker", "same")
        #expect(!r.bus.beginRunnerChange("worker", session: "other"))
        r.bus.setState("worker", .running)
        #expect(!r.bus.beginRunnerChange("worker", session: "same"))
        r.bus.setState("worker", .idle)
        r.io.screen = CompactTests().deshi("draft")
        #expect(!r.bus.beginRunnerChange("worker", session: "same"))
        r.io.screen = CompactTests().deshi("")
        #expect(r.bus.beginRunnerChange("worker", session: "same"))
        #expect(r.send("wait for the new process")["delivered"] as? Bool == false)
        r.hook("Stop")
        r.wait(20)
        #expect(r.io.written.isEmpty)
        #expect(r.bus.info("worker")?.queued == 1)
        #expect(r.bus.info("worker")?.state == .starting)
        r.target = try #require(r.bus.finishRunnerChange("worker"))
        r.hook("SessionStart")
        r.bus.setState("worker", .idle)
        r.bus.tick()
        #expect(r.io.written.count == 1)
        #expect(r.bus.sessionId("worker") == "same")
    }

    @Test @MainActor func contextWarningIncludesTheLastPromptAndCompletionOnce() throws {
        let data = Data(#"{"request_id":"r","runner_telemetry":{"prompt_cached_tokens":3000,"prompt_eval_tokens":500,"generation_tokens":600}}"#.utf8)
        let used = try JSONDecoder().decode(RunnerTurn.self, from: data).tokensUsed
        #expect(used == 4100)
        let attached = Data(#"{"request_id":"r","context_tokens":4321}"#.utf8)
        #expect(try JSONDecoder().decode(RunnerTurn.self, from: attached).tokensUsed == 4321)
        let cut = Data(#"{"request_id":"r","context_tokens":5,"harness":{"cut_off":true}}"#.utf8)
        #expect(try JSONDecoder().decode(RunnerTurn.self, from: cut).tokensUsed == nil)
        var next = RunnerRoles.Target(url: "http://127.0.0.1:8080/v1", model: "next", role: "primary", instance: "i-2")
        let binding = RunnerRoles.Binding(id: "b", name: "one", kind: .pi, target: next, busy: false)
        next.context = 4096
        let words = RunnerRoles.changeNote(from: binding, to: next, used: used)
        #expect(words.contains("4100") && words.contains("4096") && words.contains("compaction"))
        #expect(words.contains("Tool support unknown"))
        #expect(words.contains("Pi needs at least 8192 tokens"))
        next.context = 32768
        #expect(next.contextWarning(for: .pi)?.contains("40480") == true)
        next.context = 40480
        #expect(next.contextWarning(for: .pi) == nil)
        next.context = 40479
        #expect(next.contextWarning(for: .pi) != nil)
        #expect(next.contextWarning(for: .deshi) == nil)
        next.context = nil
        #expect(next.contextWarning(for: .pi) == nil)
    }

    @Test func theVersionsSayOneThingAboutTheEarlierRunner() throws {
        func rows(_ json: String) throws -> [String] { try RunnerRoles.versionRows(Data(json.utf8)).map(\.title) }
        // Only the earlier Runner: the next start copies it in, and nothing says that none is installed.
        let earlier = #"{"path":"/home/me/.dojo/runner/runner","version":"1.26.0","usable":true,"reason":null}"#
        let copied = try rows(#"{"versions":[],"offers":[],"selected":null,"next_start":null,"error":null,"earlier":"# + earlier + "}")
        #expect(copied.contains("Next start · the earlier Runner 1.26.0 at /home/me/.dojo/runner/runner, copied into the versions first, by its built-in digest"))
        #expect(!copied.contains { $0.contains("no Runner is installed") })
        // Then it is installed by that digest alone, which is a verification record of its own.
        let installed = try rows(#"{"versions":[{"version":"1.26.0","binary_checks":["built_in_digest"]}],"offers":[],"#
                                 + #""next_start":"/home/me/.dojo/runner-control/versions/1.26.0/runner","earlier":null}"#)
        #expect(installed.contains("Installed 1.26.0 · built-in digest only"))
        #expect(installed.filter { $0.hasPrefix("Next start") } == ["Next start · /home/me/.dojo/runner-control/versions/1.26.0/runner"])
        let none = try rows(#"{"versions":[{"version":"1.25.0","binary_checks":[]}],"offers":[]}"#)
        #expect(none.contains("Installed 1.25.0 · no verification record"))
        // Refused: one row says what is missing and why.
        let refused = try rows(#"{"versions":[],"offers":[],"error":{"message":"no Runner is installed. It is a link"},"#
                               + #""earlier":{"path":"/x","version":null,"usable":false}}"#)
        #expect(refused.filter { $0.contains("Next start") || $0.contains("no Runner") } == ["no Runner is installed. It is a link"])
    }
}
