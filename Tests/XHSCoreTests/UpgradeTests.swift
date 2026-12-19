import Foundation
import Testing
@testable import XHSCore

/// An upgrade must leave what a person already has in working order. The state here is made by an
/// older build of a program, never by hand, and then met by the newer build:
///
///     DOJO_UPGRADE_OLD_BOCKA=/path/to/an/older/bocka DOJO_CONTRACT_BOCKA=/path/to/the/new/one \
///     DOJO_UPGRADE_OLD_DESHI=/path/to/an/older/deshi DOJO_CONTRACT_DESHI=/path/to/the/new/one \
///       swift test --filter UpgradeTests
///
/// Without the programs the checks say they skipped; with `DOJO_CONTRACT_REQUIRED=1` a missing one is
/// a failure, as for the contract checks.
@MainActor
@Suite struct UpgradeTests {
    private static let path = SuitePrograms.environment["PATH"] ?? "/usr/bin:/bin"

    /// A picture of one dot, for a plan item to carry.
    private static let dot = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==")!

    /// A plan that an older Bocka made, with a claim, a question for its owner and a picture in it, is
    /// read whole by the newer one, which changes an item. The older one can still read the plan after.
    @Test func aPlanFromAnOlderBockaIsReadChangedAndStillReadByIt() async throws {
        guard let old = SuitePrograms.program("DOJO_UPGRADE_OLD_BOCKA", "older bocka"),
              let new = SuitePrograms.program("DOJO_CONTRACT_BOCKA", "bocka") else { return }
        let fm = FileManager.default
        let root = fixtureDirectory.appendingPathComponent("dojo-upgrade-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let plan = root.appendingPathComponent("plan").path
        let picture = root.appendingPathComponent("dot.png")
        try Self.dot.write(to: picture)
        let environment = ["PATH": Self.path, "HOME": root.path, "BOCKA_CONFIG_DIR": root.appendingPathComponent("config").path,
                           "BOCKA_CACHE_DIR": root.appendingPathComponent("cache").path,
                           "BOCKA_LOCK_DIR": root.appendingPathComponent("locks").path, "BOCKA_STORE": plan]
        func run(_ program: String, _ words: String...) async throws -> SuitePrograms.Ran {
            try await SuitePrograms.run(program, words, environment)
        }

        // The older build makes the plan as a person would have left it.
        for words in [["init", plan, "--name", "Before the upgrade"], ["project", "new", "T", "Test"],
                      ["new", "--parent", "T", "--title", "Claimed"], ["new", "--parent", "T", "--title", "Asked"],
                      ["claim", "T1", "--as", "worker"],
                      ["set", "T2", "owner_decision=Which way?", "owner_options=This way :: it is shorter | That way"],
                      ["attach", "T2", picture.path, "--caption", "One dot"]] {
            let made = try await SuitePrograms.run(old, words, environment)
            #expect(made.code == 0, "the older bocka, \(words.prefix(2)): \(made.all)")
        }

        // The newer build reads all of it.
        let checked = try await run(new, "check")
        #expect(checked.code == 0, "\(checked.all)")
        #expect(try await run(new, "show", "T1").out.contains("claimed_by: worker"))
        let asked = try await run(new, "show", "T2")
        #expect(asked.out.contains("Which way?") && asked.out.contains("This way"), "\(asked.all)")
        #expect(asked.out.contains("![One dot]("), "\(asked.all)")
        #expect(try await run(new, "waiting").out.contains("T2"))

        // A linked desktop can review this earlier plan even while another plan is open.
        let bus = Bus()
        let link = IssueLink(id: "T2", store: plan).assigned()
        _ = bus.add(name: "worker", kind: .deshi, assignment: link.assignment)
        let review = try #require(bus.deshiReview("worker", issue: link, target: nil))
        let question = await bus.activityDetails(for: review, directory: root.path, diff: false)
        #expect(question.contains("Which way?") && question.contains("This way") && question.contains("it is shorter"))
        #expect(!question.contains("One dot") && !question.contains(plan))

        // It changes an item.
        let changed = try await run(new, "set", "T1", "body+=A line the newer build wrote.", "--as", "worker")
        #expect(changed.code == 0, "\(changed.all)")

        // The older build still reads the plan, the newer one's change included, and can go on writing.
        let again = try await run(old, "check")
        #expect(again.code == 0, "the older bocka after the newer one wrote: \(again.all)")
        let seen = try await run(old, "show", "T1")
        #expect(seen.out.contains("A line the newer build wrote.") && seen.out.contains("claimed_by: worker"), "\(seen.all)")
        let released = try await run(old, "release", "T1", "--as", "worker")
        #expect(released.code == 0, "\(released.all)")
        let answer = try await run(old, "set", "T2", "owner_decision=", "owner_options=", "--as", "worker")
        #expect(answer.code == 0, "\(answer.all)")
        let done = try await run(new, "set", "T2", "status=done", "evidence=test:example", "--as", "worker")
        #expect(done.code == 0, "\(done.all)")
        let completion = await bus.activityDetails(for: review, directory: root.path, diff: false)
        #expect(completion.contains("done") && completion.contains("test:example") && !completion.contains("Which way?"))
        #expect(try await run(new, "check").code == 0)
    }

    /// A session an older Deshi saved is continued by the newer one, with the earlier turn carried
    /// along. Both find the model server through `DOJO_RUNNER_URL`, on a port that is not the usual one.
    @Test func aSessionFromAnOlderDeshiIsContinuedByTheNewer() async throws {
        guard let old = SuitePrograms.program("DOJO_UPGRADE_OLD_DESHI", "older deshi"),
              let new = SuitePrograms.program("DOJO_CONTRACT_DESHI", "deshi") else { return }
        let fm = FileManager.default
        let root = fixtureDirectory.appendingPathComponent("dojo-upgrade-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let work = root.appendingPathComponent("work")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let model = try await SuitePrograms.startModelServer(in: root, path: Self.path)
        defer { model.server.stop() }
        #expect(model.port != 8080)
        let environment = ["PATH": Self.path, "HOME": root.path, "DOJO_RUNNER_URL": "http://127.0.0.1:\(model.port)/v1"]
        func requests() -> [String] {
            ((try? String(contentsOf: model.requests, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }

        // A desktop looking for history must never start a turn or create a session.
        let id = UUID().uuidString.lowercased()
        let sessions = root.appendingPathComponent("unused")
        var probe = environment
        probe["DESHI_SESSION_DIR"] = sessions.path
        for diff in [false, true] {
            let words = DeshiChanges.words(session: id, workspace: work.path, diff: diff)
            #expect(words.contains("--json"))
            let reply = try await SuitePrograms.run(old, words, probe, in: work)
            let result = DeshiChanges.read(Data(reply.out.utf8), exit: reply.code, session: id, diff: diff, tokens: [])
            #expect(reply.code != 0 && (result == .unavailable || result == .missing))
            #expect(requests().isEmpty)
            #expect(!fm.fileExists(atPath: sessions.appendingPathComponent(id + ".jsonl").path))
        }

        let first = try await SuitePrograms.run(old, ["--model", "test", "-p", "Remember the word amber-629."], environment, in: work)
        #expect(first.code == 0, "the older deshi: \(first.all)")
        #expect(first.out.contains("Done."), "\(first.all)")
        // It asked the server the variable names, not the usual port.
        let before = requests()
        #expect(before.contains { $0.contains("amber-629") }, "the stand-in server was not asked: \(before.count) requests")

        let second = try await SuitePrograms.run(new, ["--model", "test", "--continue", "-p", "Which word was it?"], environment, in: work)
        #expect(second.code == 0, "the newer deshi: \(second.all)")
        #expect(second.out.contains("Done."), "\(second.all)")
        // The request of the continued turn carries both turns: the session was found and read.
        let after = requests().dropFirst(before.count)
        #expect(after.contains { $0.contains("Which word was it?") && $0.contains("amber-629") },
                "the continued turn did not carry the earlier one: \(after.map { $0.prefix(300) })")
    }
}
