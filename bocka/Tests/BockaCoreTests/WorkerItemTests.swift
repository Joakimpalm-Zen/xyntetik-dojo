import Foundation
import Testing
@testable import BockaCore

@Suite struct WorkerItemTests {
    @Test func explicitRepositoriesTakePrecedenceOverTheProjectMap() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = BockaConfig(dir: dir)
        var item = Item(id: "A1", title: "Test", kind: .category, project: "A", rank: 1)
        func selection() -> WorkerItem { WorkerItem(item: item, store: "/example", config: config) }
        #expect(selection().repos.isEmpty)
        try "owner = example\nAB = ignored\nA = demo\n".write(to: dir.appendingPathComponent("evidence-repos"),
                                                                     atomically: true, encoding: .utf8)
        #expect(selection().repos == ["demo"])
        item.repos = ["first", "second"]
        #expect(selection().repos == item.repos)
        #expect(selection().id == "A1")
    }
}
