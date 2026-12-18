import Foundation
import Testing
@testable import BockaCore

@Suite struct CLIJSONTests {
    @Test func readCommandsEmitOneJSONValueAndKeepDiagnosticsOffStdout() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cli-json-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        var m = try testMutator(dir: dir)
        try m.createProject("R", title: "Project")
        let id = try #require(m.create(parent: "R", title: "Needle \"quoted\"").createdID)
        try m.edit(id, ItemEdit(body: "Unicode café\nsecond line", reviewed: true))
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent(".build/debug/bocka")
        func call(_ args: [String]) throws -> (Int32, Data, String) {
            let p = Process(), out = Pipe(), err = Pipe()
            p.executableURL = binary
            p.arguments = args + ["--json", "--dir", dir.path]
            p.environment = ProcessInfo.processInfo.environment.merging(["BOCKA_LOCK_DIR": dir.appendingPathComponent(".test-locks").path,
                                                                     "BOCKA_CACHE_DIR": dir.appendingPathComponent(".test-cache").path]) { _, n in n }
            p.standardOutput = out; p.standardError = err
            try p.run(); p.waitUntilExit()
            return (p.terminationStatus, out.fileHandleForReading.readDataToEndOfFile(),
                    String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        }
        for args in [["list"], ["show", id], ["ready"], ["waiting"], ["active"], ["log"], ["search", "Needle"]] {
            let (code, data, error) = try call(args)
            #expect(code == 0, "\(args): \(error)")
            let doc = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(doc["schema_version"] as? Int == 1)
            #expect(doc["command"] as? String == args[0])
        }
        let (_, shown, _) = try call(["show", id])
        let doc = try #require(JSONSerialization.jsonObject(with: shown) as? [String: Any])
        let item = try #require(doc["item"] as? [String: Any])
        #expect(item["body"] as? String == (try Store.load(dir).item(id)?.body))
        #expect(item["reviewed"] as? Bool == true)
        #expect(item["rank"] is Int)
        let (code, data, diagnostic) = try call(["show", "R999"])
        #expect(code != 0 && data.isEmpty && diagnostic.contains("no item"))
        try Data("not front matter\n".utf8).write(to: dir.appendingPathComponent("items/R/R99.md"))
        let (ok, partial, warning) = try call(["list"])
        #expect(ok == 0 && warning.contains("warning:"))
        _ = try JSONSerialization.jsonObject(with: partial)

    }
}
