import Foundation
import Testing
@testable import BockaCore

@Suite struct SweepTests {
    @Test func invalidUTF8CannotSilentlyChangeTheBodyOnEdit() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try StoreFolder.create(at: dir)
        var mutator = try testMutator(dir: dir)
        try mutator.createProject("R", title: "Project")
        let created = try mutator.create(parent: "R", title: "Task")
        let id = try #require(created.createdID)
        let url = dir.appendingPathComponent("items/R/\(id).md")
        var bytes = try Data(contentsOf: url)
        bytes.append(contentsOf: [0xFF, 0x0A])
        try bytes.write(to: url)
        try mutator.reload()
        #expect(mutator.store.readOnlyReason != nil)
        #expect(throws: (any Error).self) { try mutator.edit(id, ItemEdit(title: "Changed")) }
        #expect(try Data(contentsOf: url) == bytes)
    }
}

extension SweepTests {
    @Test func assignmentMoveRefusalUsesAn() {
        let store = Store(items: [
            Item(id: "R1", title: "Segment", kind: .segment, project: "R", rank: 10),
            Item(id: "R2.1.1", title: "Task", kind: .assignment, project: "R", rank: 10),
        ])
        #expect(store.moveRefusal("R2.1.1", parent: "R1") == "an assignment cannot go under the segment R1")
    }
}
