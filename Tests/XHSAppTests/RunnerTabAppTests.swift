import Darwin
import Foundation
import Testing
@testable import XHSApp
@testable import XHSCore

/// The Runner tab in the Mac window. What it asks, how it reads the answer and when it may ask are
/// the core's (`RunnerControlTests`); this is only that the window's model has the tab where a control
/// program is beside the app, puts it before All, and asks when the tab is shown and not before.
///
/// The control program here is a stand-in the test writes, beside a file that stands for the app. Every root
/// is a temporary folder and every port a free one. No supervisor, Runner or model is started.
@MainActor @Suite struct RunnerTabAppTests {
    private static func temp(_ tag: String) throws -> URL {
        let dir = fixtureDirectory.appendingPathComponent("runner-tab-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A port nothing listens on: the kernel's pick for a socket bound to port 0.
    private static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) } }
        var out = sockaddr_in()
        _ = withUnsafeMutablePointer(to: &out) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: out.sin_port))
    }

    /// A model that copies and installs no tools, for the app whose program would be `program`.
    private static func model(_ root: URL, beside program: URL) -> AppModel {
        AppModel(stateRoot: root, smoke: false, policy: .stage, port: freePort(),
                 tools: AppModel.Tools(copy: { nil }, install: { done in done(nil) }), runnerBeside: program)
    }

    @Test func withoutAControlProgramBesideTheAppTheStripIsAsItWas() throws {
        let folder = try Self.temp("none")
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = Self.model(folder.appendingPathComponent("state"), beside: folder.appendingPathComponent("XyntetikDojo"))
        defer { model.closeAll() }
        #expect(model.runnerTab == nil)
        #expect(!model.tabStrip.contains(.runner))
        // A tab the strip does not have shows All, as for any other.
        model.show(.runner)
        #expect(model.shown == .all)
        #expect(model.runnerRows.isEmpty && !model.runnerLooking)
    }

    @Test func withOneTheTabIsBeforeAllAndAsksWhenItIsShownAndNotBefore() async throws {
        let folder = try Self.temp("with")
        defer { try? FileManager.default.removeItem(at: folder) }
        // The stand-in writes down every call and answers that no supervisor runs, in the control program's
        // own words (its contract file).
        let helper = folder.appendingPathComponent(RunnerControl.helperName)
        let contract = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("dojo-runner/tests/contract/look-none.json")
        try FileManager.default.copyItem(at: contract, to: URL(fileURLWithPath: helper.path + ".answer"))
        try Data("#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$0.calls\"\ncat \"$0.answer\"\n".utf8).write(to: helper)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        let calls = { ((try? String(contentsOfFile: helper.path + ".calls", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

        let model = Self.model(folder.appendingPathComponent("state"), beside: folder.appendingPathComponent("XyntetikDojo"))
        defer { model.closeAll() }
        let strip = model.tabStrip
        let runner = try #require(strip.firstIndex(of: .runner))
        let all = try #require(strip.firstIndex(of: .all))
        #expect(runner < all)
        // A model that is up has asked nothing.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(calls().isEmpty && model.runnerRows.isEmpty && !model.runnerLooking)

        model.show(.runner)
        #expect(model.shown == .runner)
        let until = Date().addingTimeInterval(20)
        while model.runnerLooking || model.runnerRows.count != 2, Date() < until { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(model.runnerRows.map(\.text) == ["No Runner supervisor runs, so nothing is managed here.",
                                                 "This status check started and changed nothing."])
        // With no supervisor, the memory is read once by the program itself, which starts nothing either.
        while calls().count < 2, Date() < until { try await Task.sleep(nanoseconds: 20_000_000) }
        #expect(calls() == ["status --if-running --json", "machine --json"])
        // The card is there with this computer's memory, and no buttons in a window that manages no controller.
        #expect(model.runnerLocal?.status.text == "Local controller not running" && model.runnerLocal?.actions.isEmpty == true)

        // Away from the tab nothing asks.
        model.show(.all)
        try await Task.sleep(nanoseconds: 500_000_000)
        #expect(model.shown == .all && calls().count == 2)
    }
}
