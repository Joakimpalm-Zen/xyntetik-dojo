#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Foundation
import Testing
@testable import XHSCore

/// The window's look at the Runner control plane. It reads what the control program answers and
/// starts nothing. The answers these tests read are the control program's own files, in
/// `dojo-runner/tests/contract`, which its tests hold to what it writes; the programs these tests run are
/// stand-ins written here, never the control program and never a Runner.
@Suite struct RunnerControlTests {
    static let contract = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("dojo-runner/tests/contract")

    static func file(_ name: String) throws -> Data {
        try Data(contentsOf: contract.appendingPathComponent(name))
    }

    /// An answer with `result` in it, as the control program writes one.
    static func answer(_ result: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["schema": RunnerControl.schema, "id": NSNull(), "ok": true, "result": result])
    }

    static func status() throws -> Any {
        try JSONSerialization.jsonObject(with: file("status.json"))
    }

    // MARK: reading an answer
    @Test func rolesAndPausesStayVisibleWithoutLeakingAddresses() throws {
        var result = try #require(Self.status() as? [String: Any])
        var instances = try #require(result["instances"] as? [[String: Any]])
        instances[0]["state"] = "stopped"
        instances[0]["pause"] = ["since": "last night", "release": ["message": "GPU measurement unavailable"]]
        result["instances"] = instances
        result["roles"] = [
            "roles": ["primary": ["profile_id": "local"], "helper": NSNull()],
            "harness_roles": ["pi": "primary", "deshi": "helper"]
        ] as [String: Any]
        result["local_override"] = ["state": "invalid", "reason": "missing model", "env": ["KEY=value-to-hide"]]
        let read = try RunnerControl.read(Self.answer(result), exit: 0)
        let text = RunnerControl.text(read)
        #expect(text.contains("Saved roles · Primary: local"))
        #expect(text.contains("Local override invalid"))
        #expect(text.contains("missing model"))
        #expect(!text.contains("value-to-hide"))
        #expect(text.contains("Helper: uses Primary"))
        #expect(text.contains("Deshi: helper"))
        #expect(text.contains("worker: paused"))
        #expect(text.contains("GPU measurement unavailable"))
        instances[0]["state"] = "draining"
        result["instances"] = instances
        let waiting = try RunnerControl.read(Self.answer(result), exit: 0)
        #expect(RunnerControl.text(waiting).contains("worker: draining"))
        #expect(!RunnerControl.text(waiting).contains("worker: paused"))
    }


    @Test func theContractsStatusIsRead() throws {
        guard case .status(let status) = RunnerControl.read(try Self.answer(Self.status()), exit: 0) else {
            Issue.record("the contract's status was not read as one")
            return
        }
        #expect(status.supervisor == RunnerControl.Supervisor(version: "0.1.0", pid: 4100, startedAt: "2026-12-15T22:04:09.000Z", warnings: []))
        #expect(status.instances == [
            RunnerControl.Instance(name: "worker", state: "serving", startedBy: "cli", profile: "inkling-q4", model: "model.gguf",
                                   address: "http://127.0.0.1:18200", runnerVersion: "1.25.1", warnings: ["not_answering"], failure: nil),
            RunnerControl.Instance(name: "helper", state: "failed", startedBy: "desktop", profile: "small", model: nil, address: nil,
                                   runnerVersion: "1.25.1", warnings: [], failure: "error: small.gguf is not a GGUF file"),
        ])
        #expect(status.endpoints == [
            RunnerControl.Endpoint(name: "by-hand", address: "http://127.0.0.1:8080", reachable: true, server: "runner",
                                   runnerVersion: "1.25.1", model: nil),
        ])
    }

    @Test func noSupervisorAndARefusalAreTheirOwnAnswers() throws {
        #expect(RunnerControl.read(try Self.file("look-none.json"), exit: 0) == .noSupervisor)
        guard case .refused(let why) = RunnerControl.read(try Self.file("look-refused.json"), exit: 3) else {
            Issue.record("a refusal was not read as one")
            return
        }
        #expect(why.contains("supervisor.lock is a link or no ordinary file"))
    }

    @Test func whatIsNoAnswerIsNotTakenForOne() throws {
        func unreadable(_ text: String, exit: Int32 = 0) -> String? {
            if case .unreadable(let why) = RunnerControl.read(Data(text.utf8), exit: exit) { return why }
            return nil
        }
        // An older control program does not know the option: it says so on its other output and ends with 2.
        #expect(unreadable("", exit: 2)?.contains("does not know how to look") == true)
        #expect(unreadable("\n", exit: 1)?.contains("ended with 1") == true)
        #expect(unreadable("no supervisor runs\n") != nil)
        #expect(unreadable(#"{"schema":"dojo.runner.v2","id":null,"ok":true,"result":{"supervisor":null}}"#)?.contains("dojo.runner.v2") == true)
        #expect(unreadable(#"{"schema":"dojo.runner.v1","id":null,"ok":true}"#) != nil)
        // A list where a supervisor is expected is no supervisor that runs.
        #expect(unreadable(#"{"schema":"dojo.runner.v1","id":null,"ok":true,"result":{"supervisor":[]}}"#) != nil)
        // What a later version adds is passed over.
        let later = #"{"schema":"dojo.runner.v1","id":null,"ok":true,"colour":"red","result":{"supervisor":null,"hosts":[]}}"#
        #expect(RunnerControl.read(Data(later.utf8), exit: 0) == .noSupervisor)
        // That no supervisor runs has to be said. A result that does not name one says nothing about it: it is
        // what a command that only ends a supervisor answers, and not what a look does.
        #expect(unreadable(#"{"schema":"dojo.runner.v1","id":null,"ok":true,"result":{}}"#)?.contains("does not say whether a supervisor runs") == true)
        #expect(unreadable(#"{"schema":"dojo.runner.v1","id":null,"ok":true,"result":{"instances":[],"endpoints":[]}}"#) != nil)
        // A supervisor without its lists is no status: an empty list has to be said too.
        let supervisor = #""supervisor":{"version":"0.1.0","pid":4100,"started_at":"2026-12-15T22:04:09.000Z","protocol":1,"warnings":[]}"#
        #expect(unreadable(#"{"schema":"dojo.runner.v1","id":null,"ok":true,"result":{"# + supervisor + "}}")?.contains("does not say what it manages") == true)
        let whole = #"{"schema":"dojo.runner.v1","id":null,"ok":true,"result":{"# + supervisor + #","instances":[],"endpoints":[]}}"#
        if case .status(let status) = RunnerControl.read(Data(whole.utf8), exit: 0) {
            #expect(status.instances.isEmpty && status.endpoints.isEmpty)
        } else {
            Issue.record("a supervisor with empty lists was not read as a status")
        }
        // A program that ended badly has not answered well, whatever it wrote before.
        for good in [later, whole] {
            #expect(unreadable(good, exit: 3)?.contains("ended with 3") == true)
            #expect(unreadable(good, exit: 137)?.contains("ended with 137") == true)
        }
        // A refusal is the program's own word, with the code it ends with then, and with what a later version adds.
        let refusal = #"{"schema":"dojo.runner.v1","id":null,"ok":false,"colour":"red","error":{"code":"internal","message":"the records are another supervisor's","retryable":false,"details":{},"more":1}}"#
        for exit: Int32 in [3, 1] {
            #expect(RunnerControl.read(Data(refusal.utf8), exit: exit) == .refused("the records are another supervisor's"))
        }
    }

    // MARK: nothing with credentials is kept

    /// A token of a known shape, put together here so that this file does not hold one. The same for the
    /// addresses below: no line of this file has a name and a password in an address.
    static let token = "hf_" + "abcdefghijklmnopqrstuvwxyz0123456789"

    @Test func noCredentialsAreKeptFromAnAnswer() throws {
        var status = try #require(try Self.status() as? [String: Any])
        var instances = try #require(status["instances"] as? [[String: Any]])
        var endpoints = try #require(status["endpoints"] as? [[String: Any]])
        instances[0]["url_here"] = "http://owner:" + "hunter2secret" + "@127.0.0.1:18200/v1?api_key=querysecret1&n=2"
        instances[1]["failure"] = ["code": "exited_at_start", "message": "could not fetch https://tokenasname" + "@models.example/x and HF_TOKEN=" + Self.token]
        endpoints[0]["url"] = "https://name:" + "endpointsecret" + "@host.example:8443/v1?access_token=querysecret2"
        endpoints[0]["name"] = "by\u{1B}[31mhand\nsecond row"
        status["instances"] = instances
        status["endpoints"] = endpoints
        let seen = RunnerControl.read(try Self.answer(status), exit: 0)
        guard case .status(let read) = seen else {
            Issue.record("not read as a status")
            return
        }
        let all = "\(read)\n" + RunnerControl.text(seen)
        for secret in ["hunter2secret", "owner:", "querysecret1", "tokenasname", Self.token, "endpointsecret", "querysecret2"] {
            #expect(!all.contains(secret), "\(secret) is kept")
        }
        // What is no secret stays, so that the row still says where the server is.
        #expect(read.instances[0].address == "http://[redacted: credentials]@127.0.0.1:18200/v1?api_key=[redacted: secret]&n=2")
        #expect(read.endpoints[0].address == "https://[redacted: credentials]@host.example:8443/v1?access_token=[redacted: secret]")
        // A name is one row and has nothing in it that a terminal or a label would act on.
        #expect(read.endpoints[0].name == "by [31mhand second row")
        // A refusal is shown in the program's own words, which can quote an address.
        let refused = #"{"schema":"dojo.runner.v1","id":null,"ok":false,"error":{"code":"internal","message":"cannot reach http://u:"# + "refusedsecret" + #"@127.0.0.1:9/"}}"#
        #expect(RunnerControl.read(Data(refused.utf8), exit: 3) == .refused("cannot reach http://[redacted: credentials]@127.0.0.1:9/"))
        // And a string is no longer than a row can be.
        #expect(RunnerControl.shown(String(repeating: "x", count: 5000)).count < 420)
    }

    // MARK: which program is asked

    static func folder() throws -> URL {
        let folder = fixtureDirectory.appendingPathComponent("runner-control-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return folder
    }

    /// A stand-in for the control program in a folder of its own, beside a file that stands for the app.
    static func standIn(_ script: String, mode: Int = 0o755) throws -> (app: URL, helper: URL) {
        let folder = try folder()
        let helper = folder.appendingPathComponent(RunnerControl.helperName)
        try TestProgram.writeScript("#!/bin/sh\n" + script + "\n", to: helper)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: helper.path)
        return (folder.appendingPathComponent("xyntetik-dojo"), helper)
    }

    @Test func onlyARegularProgramBesideTheAppIsUsed() throws {
        let none = try Self.folder()
        defer { try? FileManager.default.removeItem(at: none) }
        #expect(RunnerControl.helper(beside: none.appendingPathComponent("xyntetik-dojo")) == nil)

        let (app, helper) = try Self.standIn("exit 0")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        #expect(RunnerControl.helper(beside: app) == .success(helper))

        func refused(_ make: (URL) throws -> Void) throws -> String? {
            let folder = try Self.folder()
            defer { try? FileManager.default.removeItem(at: folder) }
            try make(folder.appendingPathComponent(RunnerControl.helperName))
            if case .failure(let why)? = RunnerControl.helper(beside: folder.appendingPathComponent("xyntetik-dojo")) { return why }
            return nil
        }
        // A link to a program is not followed, whatever it leads to: here to the stand-in that would be used.
        #expect(try refused { try FileManager.default.createSymbolicLink(at: $0, withDestinationURL: helper) }?.contains("a link or no regular file") == true)
        #expect(try refused { try FileManager.default.createSymbolicLink(atPath: $0.path, withDestinationPath: "/bin/sh") }?.contains("a link or no regular file") == true)
        #expect(try refused { try FileManager.default.createDirectory(at: $0, withIntermediateDirectories: false) }?.contains("a link or no regular file") == true)
        #expect(try refused {
            try Data("#!/bin/sh\n".utf8).write(to: $0)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: $0.path)
        }?.contains("is not a program") == true)
        #expect(try refused {
            try Data("#!/bin/sh\n".utf8).write(to: $0)
            try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: $0.path)
        }?.contains("can be changed by others") == true)
    }

    // MARK: the look

    /// Asks a stand-in. A program that was written a moment ago can be busy for another moment, where another
    /// test started a program while the file was open; then it is asked again.
    static func ask(_ helper: URL, timeout: TimeInterval = 20) async -> RunnerControl.Seen {
        for _ in 0..<50 {
            let seen = await RunnerControl.look(helper: helper, timeout: timeout)
            if seen != .unreadable("the control program could not be started") { return seen }
            usleep(20_000)
        }
        return .unreadable("the control program could not be started")
    }

    @Test func theProgramIsAskedToLookAndNothingElse() async throws {
        // It writes down what it was asked and with which home, and answers from a file beside it.
        let (app, helper) = try Self.standIn(#"printf '%s\n' "$*" > "$0.asked"; printf '%s\n' "$HOME" > "$0.home"; cat "$0.answer""#)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let beside = { (name: String) in URL(fileURLWithPath: helper.path + "." + name) }
        try Self.file("look-none.json").write(to: beside("answer"))
        #expect(await Self.ask(helper) == .noSupervisor)
        #expect(try String(contentsOf: beside("asked"), encoding: .utf8) == "status --if-running --json\n")
        // The program gets this app's own environment, with no folder chosen for it.
        #expect(try String(contentsOf: beside("home"), encoding: .utf8) == (ProcessInfo.processInfo.environment["HOME"] ?? "") + "\n")
        try Self.answer(Self.status()).write(to: beside("answer"))
        guard case .status(let status) = await Self.ask(helper) else {
            Issue.record("the status was not read")
            return
        }
        #expect(status.instances.map(\.name) == ["worker", "helper"])
        try Self.file("look-refused.json").write(to: beside("answer"))
        guard case .refused = await Self.ask(helper) else {
            Issue.record("the refusal was not read")
            return
        }
    }

    /// The bounds here and in the test of a look that is given up are on the look, whose answer and timer run
    /// on threads of their own. The caller is resumed by the threads the tests share: on a hosted Mac with
    /// three cores, in the whole suite, that came 14.8 seconds after a limit of one, and the test had waited
    /// 11.7 seconds more before its clock began. So both run in a process of their own, timed by a clock that
    /// only goes forward.
    @Test func aProgramThatDoesNotAnswerIsEndedWithWhatItStarted() async {
        await #expect(processExitsWith: .success) { try await RunnerControlTests().aProgramThatDoesNotAnswerIsEndedWithWhatItStartedApart() }
    }

    func aProgramThatDoesNotAnswerIsEndedWithWhatItStartedApart() async throws {
        // It starts a program of its own, writes down both numbers, and never answers.
        let (app, helper) = try Self.standIn(#"sleep 60 & echo "$$ $!" > "$0.pids"; wait"#)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let began = DispatchTime.now()
        #expect(await Self.ask(helper, timeout: 1) == .silent(seconds: 1))
        #expect(DispatchTime.now() < began + 10)
        let numbers = try String(contentsOfFile: helper.path + ".pids", encoding: .utf8).split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { pid_t($0) }
        #expect(numbers.count == 2)
        let until = DispatchTime.now() + 10
        while numbers.contains(where: Self.runs), DispatchTime.now() < until { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(!numbers.contains(where: Self.runs), "the program or what it started still runs")
    }

    /// Whether a program runs: not gone, and on Linux not ended with nobody having collected it yet.
    static func runs(_ pid: pid_t) -> Bool {
        guard kill(pid, 0) == 0 else { return false }
        #if os(Linux)
        let stat = (try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8)) ?? ""
        return stat.split(separator: ")").last?.split(separator: " ").first != "Z"
        #else
        return true
        #endif
    }

    /// The window closes while a look is under way: the question is given up, and the program that was asked
    /// is ended at once with what it started, long before its time limit.
    @Test func aLookThatIsGivenUpEndsTheProgramItAsked() async {
        await #expect(processExitsWith: .success) { try await RunnerControlTests().aLookThatIsGivenUpEndsTheProgramItAskedApart() }
    }

    func aLookThatIsGivenUpEndsTheProgramItAskedApart() async throws {
        let (app, helper) = try Self.standIn(#"sleep 60 & echo "$$ $!" > "$0.pids"; wait"#)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let look = Task { await Self.ask(helper, timeout: 60) }
        // Once it has written its numbers down it runs.
        var numbers: [pid_t] = []
        let until = DispatchTime.now() + 20
        while numbers.count != 2, DispatchTime.now() < until {
            try await Task.sleep(nanoseconds: 20_000_000)
            numbers = ((try? String(contentsOfFile: helper.path + ".pids", encoding: .utf8)) ?? "")
                .split(whereSeparator: { $0 == " " || $0 == "\n" }).compactMap { pid_t($0) }
        }
        #expect(numbers.count == 2)
        let began = DispatchTime.now()
        look.cancel()
        _ = await look.value
        while numbers.contains(where: Self.runs), DispatchTime.now() < began + 10 { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(!numbers.contains(where: Self.runs), "the program or what it started still runs")
        #expect(DispatchTime.now() < began + 10)
    }

    @Test func anAnswerThatIsTooLongOrNoneIsSaidAndNotRead() async throws {
        let (app, long) = try Self.standIn("head -c 3000000 /dev/zero | tr '\\0' x")
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        #expect(await Self.ask(long) == .unreadable("the control program's answer is longer than this Dojo reads"))
        let (otherApp, old) = try Self.standIn("echo 'dojo-runner: unknown option --if-running' >&2; exit 2")
        defer { try? FileManager.default.removeItem(at: otherApp.deletingLastPathComponent()) }
        #expect(await Self.ask(old) == .unreadable("the control program beside this Dojo does not know how to look without starting anything"))
        // A program that is gone between the look for it and the call.
        let gone = otherApp.deletingLastPathComponent().appendingPathComponent("not-there")
        #expect(await RunnerControl.look(helper: gone) == .unreadable("the control program could not be started"))
    }

    // MARK: the tab

    #if os(Linux)
    @Test @MainActor func cudaConsentPersistsAcrossTabsAndCanBeRevoked() throws {
        let (app, _) = try Self.standIn("exit 1")
        let root = app.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StatePaths(root: root.appendingPathComponent("private-state"))
        func reopen() throws -> RunnerTab {
            let roles = RunnerRoles(program: app, home: nil)
            return try #require(RunnerTab(beside: app, roles: roles, preferences: paths))
        }
        let first = try reopen()
        #expect(first.localView.studio.setup.cuda == false)
        first.localAction("cudaOn")
        let second = try reopen()
        #expect(second.localView.studio.setup.cuda == true)
        second.localAction("cudaOff")
        let third = try reopen()
        #expect(third.localView.studio.setup.cuda == false)
    }
    #endif

    /// Waits on the main actor, which the tab's own work needs meanwhile.
    @MainActor static func wait(_ seconds: TimeInterval = 20, until done: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test @MainActor func theTabAsksWhenItIsToldToOnceAtATimeAndLooksAtTheProgramEachTime() async throws {
        // It writes down every call, is slow while a file says so, and answers from another.
        let (app, helper) = try Self.standIn(#"printf '%s\n' "$*" >> "$0.calls"; if [ -e "$0.slow" ]; then sleep 60; fi; cat "$0.answer""#)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }
        let beside = { (name: String) in URL(fileURLWithPath: helper.path + "." + name) }
        let calls = { ((try? String(contentsOf: beside("calls"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        try Self.file("look-none.json").write(to: beside("answer"))
        // Once it can be started (see `ask`), what it wrote down for that is put away.
        #expect(await Self.ask(helper) == .noSupervisor)
        try FileManager.default.removeItem(at: beside("calls"))

        let tab = try #require(RunnerTab(beside: app, timeout: 30))
        var drawn = 0
        tab.onChange = { drawn += 1 }
        // Making the tab asks nothing.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(tab.rows.isEmpty && !tab.looking && drawn == 0 && calls().isEmpty)

        tab.look()
        #expect(tab.looking && tab.rows.map(\.text) == ["Asking the Runner control program."])
        await Self.wait { !tab.looking }
        #expect(tab.rows.map(\.text) == ["No Runner supervisor runs, so nothing is managed here.", "This status check started and changed nothing."])
        // With no supervisor, the memory is read once by the program itself, which starts nothing either.
        await Self.wait { calls().count >= 2 && drawn >= 3 }
        #expect(calls() == ["status --if-running --json", "machine --json"] && drawn == 3)

        // While a look is under way, another is not started. Giving it up ends the program, and the tab can look again.
        try Data().write(to: beside("slow"))
        tab.look()
        tab.look()
        await Self.wait { calls().count >= 3 }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(tab.looking && calls().count == 3)
        let began = Date()
        tab.giveUp()
        await Self.wait { !tab.looking }
        #expect(!tab.looking && Date().timeIntervalSince(began) < 10)
        try FileManager.default.removeItem(at: beside("slow"))

        // The program is looked at before every call, and not only when the tab was made. One that has become
        // a link since, here to the very program that was fit before, is not run.
        let elsewhere = app.deletingLastPathComponent().appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: helper, to: elsewhere)
        try FileManager.default.createSymbolicLink(at: helper, withDestinationURL: elsewhere)
        tab.look()
        await Self.wait(2) { !tab.looking && tab.rows.first?.warns == true }
        #expect(tab.rows.first?.text.contains("is a link or no regular file, so it is not run") == true)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(calls().count == 3 && !FileManager.default.fileExists(atPath: elsewhere.path + ".calls"))
        // And one that is gone is said to be gone.
        try FileManager.default.removeItem(at: helper)
        tab.look()
        await Self.wait(2) { tab.rows.first?.text.contains("is no longer beside this Dojo") == true }
        #expect(tab.rows.first?.text.contains("is no longer beside this Dojo") == true && !tab.looking)
        #expect(RunnerTab(beside: app) == nil)
    }

    // MARK: the tab's text

    @Test func everyAnswerHasItsRowsAndSaysThatNothingWasStarted() throws {
        let status = RunnerControl.read(try Self.answer(Self.status()), exit: 0)
        let all: [RunnerControl.Seen] = [
            .notUsed("/opt/dojo/dojo-runner is a link or no regular file, so it is not run"), .silent(seconds: 3),
            .unreadable("the control program's answer is not in the form this Dojo reads"), .refused("the records are another supervisor's"),
            .noSupervisor, status,
        ]
        for seen in all {
            let rows = RunnerControl.lines(seen)
            #expect(rows.count >= 2 && rows.last?.text == "This status check started and changed nothing.")
            for row in rows {
                #expect(!row.text.contains("  ") && !row.text.contains("\n") && !row.text.hasSuffix(".."), "\(row.text)")
            }
        }
        #expect(RunnerControl.lines(status).map(\.text) == [
            "Runner supervisor 0.1.0, process 4100, running since 2026-12-15T22:04:09.000Z.",
            "Runners it manages: 2.",
            "worker: serving, model model.gguf, profile inkling-q4, http://127.0.0.1:18200, Runner 1.25.1, started from a command line.",
            "worker warning: not_answering.",
            "helper: failed, profile small, Runner 1.25.1, started by the Dojo app.",
            "helper failed: error: small.gguf is not a GGUF file",
            "Servers it watches and did not start: 1.",
            "by-hand: http://127.0.0.1:8080, answers, runner 1.25.1.",
            "This status check started and changed nothing.",
        ])
        // What the owner should not miss is marked: a failure, a warning, a program that says nothing.
        #expect(RunnerControl.lines(status).filter(\.warns).map(\.text) == ["worker warning: not_answering.", "helper failed: error: small.gguf is not a GGUF file"])
        #expect(RunnerControl.lines(.silent(seconds: 3)).first?.warns == true)
        #expect(RunnerControl.lines(.noSupervisor).allSatisfy { !$0.warns })
        #expect(RunnerControl.text(.noSupervisor) == "No Runner supervisor runs, so nothing is managed here.\nThis status check started and changed nothing.")
    }
}

@Suite struct RunnerSocketTests {
    @Test func aLargeRequestSurvivesBackPressureAndHasABoundedWait() throws {
        var sockets: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let stream = SOCK_STREAM
        #else
        let stream = Int32(SOCK_STREAM.rawValue)
        #endif
        try #require(socketpair(AF_UNIX, stream, 0, &sockets) == 0)
        let writer = sockets[0], reader = sockets[1]
        let file = FileHandle(fileDescriptor: reader, closeOnDealloc: true)
        defer { close(writer) }
        var size: Int32 = 4096
        try #require(setsockopt(writer, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size)) == 0)
        try #require(fcntl(writer, F_SETFL, O_NONBLOCK) == 0)
        let line = Data(repeating: 65, count: 512 * 1024) + Data([10])
        #expect(throws: (any Error).self) {
            try RunnerSocket.sendAll(line, to: writer, until: DispatchTime.now().uptimeNanoseconds + 50_000_000)
        }
        var buf = [UInt8](repeating: 0, count: 16384)
        while recv(reader, &buf, buf.count, Int32(MSG_DONTWAIT)) > 0 {}
        // The parallel test suite can occupy every dispatch worker. Start the
        // reader before timing the transfer and let it own its descriptor.
        let ready = DispatchSemaphore(value: 0)
        let received = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            ready.signal()
            if (try? file.readToEnd()) == line { received.signal() }
        }
        try #require(ready.wait(timeout: .now() + 15) == .success)
        try RunnerSocket.sendAll(line, to: writer, until: DispatchTime.now().uptimeNanoseconds + 15_000_000_000)
        shutdown(writer, Int32(SHUT_WR))
        #expect(received.wait(timeout: .now() + 15) == .success)
    }

    /// What the controller works on at length has a longer deadline. What it answers at once keeps a short one:
    /// requests share one connection, and a wedged controller must not hold every pane for a minute.
    @Test func onlyRequestsTheControllerWorksOnAtLengthHaveLongerDeadlines() {
        for name in ["instance.resume", "inventory.list", "model.choices", "fit.check", "fit.preview", "profile.import",
                     "profile.options", "version.list"] {
            #expect(RunnerSocket.timeout(name) >= 55, "\(name)")
        }
        for name in ["status", "instance.start", "instance.stop", "role.resolve", "role.switch", "operation.get",
                     "profile.list", "pane.use", "turn.report"] {
            #expect(RunnerSocket.timeout(name) == 3, "\(name)")
        }
    }
}
