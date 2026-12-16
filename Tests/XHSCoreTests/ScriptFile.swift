import Foundation
import Testing
@testable import XHSCore

/// Writes a script that a test is about to run. A child process makes the file, so that this process, and so any
/// program another thread is starting from it, never has the script open for writing (see `ScriptFileTests`).
func writeScript(_ url: URL, _ body: String) throws {
    try writeProgram(url, "#!/bin/sh\n" + body + "\n")
}

/// The same for a program given whole, its first line included: one that names another shell, say.
func writeProgram(_ url: URL, _ text: String) throws {
    let draft = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-draft-\(UUID().uuidString)")
    try Data(text.utf8).write(to: draft)
    defer { try? FileManager.default.removeItem(at: draft) }
    guard let child = Launcher.Detached("/bin/sh", ["-c", "cat \"$1\" > \"$2\" && chmod 755 \"$2\"", "sh", draft.path, url.path]) else {
        throw CocoaError(.executableLoad)
    }
    _ = child.output.readDataToEndOfFile()
    child.outputEnded()
    guard child.exitCode() == 0 else { throw CocoaError(.fileWriteUnknown) }
}

@Suite struct ScriptFileTests {
    /// Linux does not run a file that any process has open for writing. A child that another thread starts while
    /// the script is being written holds it open until it has become its own program, and the shell then says
    /// "Text file busy" with status 126. The remote pane tests failed on that now and then, with the stand-in
    /// for the shim never run.
    @Test func aScriptRunsWhileOtherThreadsStartPrograms() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-script-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let refused: [String] = try await awayFromTheTests {
            let over = DispatchSemaphore(value: 0), threads = 4
            let stop = Flag()
            for _ in 0..<threads {
                Thread.detachNewThread {
                    while !stop.isSet {
                        if let child = Launcher.Detached("/bin/sh", ["-c", ":"]) {
                            _ = child.output.readDataToEndOfFile(); child.outputEnded(); _ = child.exitCode()
                        }
                    }
                    over.signal()
                }
            }
            defer { stop.set(); for _ in 0..<threads { over.wait() } }
            var refused: [String] = []
            for i in 0..<150 {
                let script = folder.appendingPathComponent("s\(i)")
                try writeScript(script, "echo ran")
                guard let child = Launcher.Detached("/bin/sh", ["-c", "'\(script.path)' 2>&1"]) else { throw CocoaError(.executableLoad) }
                let said = String(decoding: child.output.readDataToEndOfFile(), as: UTF8.self)
                child.outputEnded()
                let code = child.exitCode()
                if said != "ran\n" || code != 0 { refused.append("script \(i): status \(code), \(said)") }
            }
            return refused
        }
        #expect(refused.isEmpty, "\(refused.count) of 150 did not run: \(refused.prefix(3))")
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }
}
