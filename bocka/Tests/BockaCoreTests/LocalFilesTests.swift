import Foundation
import Testing
@testable import BockaCore

/// A cloud folder in miniature: files named here are placeholders until `arrivesAfter` status
/// checks have passed (never, when nil). Every request is counted.
final class FakeCloud: FileAvailability, @unchecked Sendable {
    var placeholders: Set<String>
    var arrivesAfter: Int?
    private(set) var requested: [String] = []
    private(set) var checks = 0

    init(placeholders: Set<String>, arrivesAfter: Int? = nil) {
        self.placeholders = placeholders
        self.arrivesAfter = arrivesAfter
    }

    func isLocal(_ url: URL) -> Bool {
        guard placeholders.contains(url.lastPathComponent) else { return true }
        checks += 1
        if let after = arrivesAfter, checks > after { return true }
        return false
    }

    func requestDownload(_ url: URL) throws { requested.append(url.lastPathComponent) }
}

@Suite struct LocalFilesTests {
    /// A store on disk with two items. R2's file is not valid front matter, so reading it at all
    /// would show up as a load error: a skipped placeholder must not.
    func plan() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        let items = dir.appendingPathComponent("items/R")
        try FileManager.default.createDirectory(at: items, withIntermediateDirectories: true)
        try "format: 1\nname: Test\n".write(to: dir.appendingPathComponent(StoreMarkerFile.fileName), atomically: true, encoding: .utf8)
        try "---\nid: R1\ntitle: One\nkind: assignment\nproject: R\nrank: 10\nstatus: open\n---\nBody.\n"
            .write(to: items.appendingPathComponent("R1.md"), atomically: true, encoding: .utf8)
        try "not front matter".write(to: items.appendingPathComponent("R2.md"), atomically: true, encoding: .utf8)
        return dir
    }

    @Test func aPlaceholderThatNeverArrivesIsSkippedAndTheStoreIsReadOnly() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = FakeCloud(placeholders: ["R2.md"])
        let started = Date()
        let store = try Store.load(dir, availability: cloud, wait: 0.3)
        #expect(Date().timeIntervalSince(started) < 5)
        #expect(cloud.requested == ["R2.md"])
        #expect(store.notLocal == ["items/R/R2.md"])
        #expect(store.item("R1") != nil)
        #expect(!store.loadErrors.contains { $0.hasPrefix("items/R/R2.md") })
        let reason = try #require(store.readOnlyReason)
        #expect(reason.contains("1 file is still in the cloud"))
        #expect(reason.contains("items/R/R2.md"))
        #expect(store.check().errors.contains("items/R/R2.md: still in the cloud, not read"))
    }

    @Test func aPlaceholderThatArrivesIsReadNormally() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.removeItem(at: dir.appendingPathComponent("items/R/R2.md"))
        let cloud = FakeCloud(placeholders: ["R1.md"], arrivesAfter: 2)
        let store = try Store.load(dir, availability: cloud, wait: 5)
        #expect(cloud.requested == ["R1.md"])
        #expect(store.notLocal.isEmpty)
        #expect(store.item("R1")?.title == "One")
        #expect(store.readOnlyReason == nil)
    }

    @Test func localFilesAreNeverRequested() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = FakeCloud(placeholders: [])
        let store = try Store.load(dir, availability: cloud, wait: 5)
        #expect(cloud.requested.isEmpty)
        #expect(store.notLocal.isEmpty)
    }

    @Test func theWaitIsBounded() {
        var clock = Date(timeIntervalSince1970: 0)
        let url = URL(fileURLWithPath: "/nowhere/R9.md")
        let missing = LocalFiles.ensure([url], availability: FakeCloud(placeholders: ["R9.md"]), wait: 20,
                                        sleep: { clock += $0 }, now: { clock })
        #expect(missing == [url])
        #expect(clock.timeIntervalSince1970 >= 20 && clock.timeIntervalSince1970 < 21)
    }

    @Test func aWriteIsRefusedWhileAFileIsInTheCloud() throws {
        let dir = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store.load(dir, availability: FakeCloud(placeholders: ["bocka-store"]), wait: 0.2)
        #expect(store.notLocal == ["bocka-store"])
        #expect(store.readOnlyReason != nil)
    }
}
