import Foundation
import SwiftTerm
import Testing
@testable import XHSCore

/// Both sides check the kernel's peer identity. Run a real interactive Deshi as
/// the direct child of the test window, with a scripted server on loopback.
@MainActor @Suite struct ApprovalContractTests {
    private final class Screen: LocalProcessDelegate {
        func dataReceived(slice: ArraySlice<UInt8>) {}
        func getWindowSize() -> winsize { winsize(ws_row: 32, ws_col: 100, ws_xpixel: 0, ws_ypixel: 0) }
        func processTerminated(_ source: LocalProcess, exitCode: Int32?) {}
    }

    @Test func bothProgramsUseTheSameOfferAndDecisions() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("contract/deshi-decide")
        func fixture(_ name: String) throws -> NSDictionary {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(name + ".json"))
            return try #require(JSONSerialization.jsonObject(with: bytes) as? NSDictionary)
        }
        let line = try JSONSerialization.data(withJSONObject: fixture("offer-bash")) + Data([10])
        let card = try #require(DeshiApproval.decode(line, tokens: []))
        #expect(card.preview == "cargo test --workspace\nprintf 'done\\n'")
        for choice in [DeshiApproval.Choice.once, .deny] {
            let reply = card.reply(choice)
            #expect(reply.last == 10 && !reply.dropLast().contains(10))
            let expected = try fixture(choice == .once ? "decision-allow-once" : "decision-deny")
            #expect(try JSONSerialization.jsonObject(with: reply) as? NSDictionary == expected)
        }
    }

    @Test func aDecisionReachesOnlyItsWaitingTool() async {
        guard SuitePrograms.program("DOJO_CONTRACT_DESHI", "deshi") != nil else { return }
        await #expect(processExitsWith: .success) {
            for choice: DeshiApproval.Choice? in [.deny, .once, nil] {
                try await ApprovalContractTests().runApart(choice)
            }
        }
    }

    private func waitFor(_ ready: () -> Bool) async throws {
        let until = ContinuousClock.now + .seconds(15)
        while !ready() && ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(20)) }
        try #require(ready())
    }

    private func runApart(_ choice: DeshiApproval.Choice?) async throws {
        let binary = try #require(SuitePrograms.program("DOJO_CONTRACT_DESHI", "deshi"))
        let root = fixtureDirectory.appendingPathComponent("dojo-permission-\(UUID().uuidString)")
        let work = root.appendingPathComponent("work")
        let fm = FileManager.default
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let path = SuitePrograms.environment["PATH"] ?? "/usr/bin:/bin"
        let model = try await SuitePrograms.startModelServer(in: root, path: path, request: .bash)
        defer { model.server.stop() }
        let bus = Bus()
        let server = try BusServer(port: 0) { bus.handle(path: $0, token: $1, body: $2) }
        let error: Error? = await withCheckedContinuation { c in server.start { c.resume(returning: $0) } }
        if let error { throw error }
        defer { server.stop() }
        let link = IssueLink(id: "M2", store: root.appendingPathComponent("plan").path).assigned()
        let token = bus.add(name: "worker", kind: .deshi, assignment: link.assignment)
        defer { bus.remove("worker") }
        let screen = Screen()
        let terminal = LocalProcess(delegate: screen, dispatchQueue: .main)
        defer { withExtendedLifetime(screen) { terminal.terminate() } }
        let plan = Launcher.plan(kind: .deshi, paneName: "worker", host: nil, port: Int(try #require(server.port)),
                                 token: token, runnerModel: "test", loginShell: "/bin/sh", directory: work.path,
                                 runnerURL: "http://127.0.0.1:\(model.port)/v1", runnerRole: "primary", issue: link)
        let env = bus.launchEnvironment(plan, from: ["HOME": root.path, "PATH": path, "TMPDIR": root.path]) {
            terminal.shellPid
        }
        try terminal.startProcessChecked(executable: binary, args: ["--model", "test", "--permission-mode", "manual", "Prepare the result."],
                                         environment: env.map { "\($0.key)=\($0.value)" }, currentDirectory: work.path).get()
        let file = work.appendingPathComponent("result.txt")
        try await waitFor { bus.approval("worker") != nil || terminal.shellPid == 0 }
        let card = try #require(bus.approval("worker"))
        #expect(card.preview == "printf approved > result.txt")
        #expect(!fm.fileExists(atPath: file.path))
        try #require(bus.decide("worker", card: card.id, choice: choice))
        if choice == nil {
            #expect(bus.info("worker")?.state == .prompt)
            terminal.send(data: Array("n".utf8)[...])
        }
        try await waitFor { bus.info("worker")?.activity?.stop == .turnEnded }
        #expect(bus.info("worker")?.activity?.decision == (choice == .once ? .once : .deny))
        if choice == .once {
            #expect(try String(contentsOf: file, encoding: .utf8) == "approved")
        } else {
            #expect(!fm.fileExists(atPath: file.path))
        }
        #expect(bus.approval("worker") == nil)
        terminal.terminate()
        try await waitFor { terminal.shellPid == 0 }
    }
}
