import Foundation
import Testing
@testable import BockaCore

/// A dated hold comes back on its date, and a verification expires after its interval. Both are
/// surfaced (`bocka due`), never released or changed by themselves.
@Suite struct WakeTests {
    private func scratch() throws -> (URL, Mutator) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try StoreFolder.create(at: dir, name: "Wake")
        var m = try testMutator(dir: dir, actor: "worker", today: { "2026-11-10" })
        try m.createProject("T", title: "Test")
        for title in ["One", "Two", "Three", "Four"] { try m.create(parent: "T", title: title) }
        return (dir, m)
    }

    @Test func aDatedHoldComesBackOnItsDateAndStaysHeld() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.setHold("T1", "hypotheses", until: "2026-12-15")
        #expect(m.store.item("T1")?.holdUntil == "2026-12-15")
        #expect(try StoreFolder.readMarker(dir)?.format == StoreMarkerFile.wakeFormat)
        #expect(m.store.due(today: "2026-12-14").isEmpty)
        let due = m.store.due(today: "2026-12-16")
        #expect(due.map(\.item.id) == ["T1"] && due.first?.kind == .wake && due.first?.daysOver == 1)
        // never released by itself: still held, and the reason says the date passed
        let readiness = try #require(m.store.readiness(of: "T1"))
        #expect(readiness.state == .held)
        #expect(m.store.readiness(of: m.store.item("T1")!, today: "2026-12-16").reason.contains("wake date 2026-12-15 passed"))
        // clearing the hold clears its date
        try m.setHold("T1", nil)
        #expect(m.store.item("T1")?.holdUntil == nil)
    }

    @Test func aWakeDateNeedsAHoldAndARealDate() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(throws: MutationError.self) { try m.edit("T2", ItemEdit(holdUntil: "2026-12-15")) }
        #expect(throws: MutationError.self) { try m.setHold("T2", "why", until: "2026-13-40") }
        #expect(throws: MutationError.self) { try m.setHold("T2", "why", until: "soon") }
        try m.setHold("T2", "why")
        try m.edit("T2", ItemEdit(holdUntil: "2027-01-02"))
        #expect(m.store.item("T2")?.holdUntil == "2027-01-02")
    }

    @Test func aVerificationExpiresAfterItsInterval() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.edit("T3", ItemEdit(verified: "today"))
        #expect(m.store.item("T3")?.verified == "2026-11-10")
        try m.edit("T4", ItemEdit(verified: "2026-10-01", verifyEvery: "2w"))
        // T3: the default 30 days; T4: two weeks from 2026-10-01 is 2026-10-15
        #expect(m.store.due(today: "2026-11-10").map(\.item.id) == ["T4"])
        let later = m.store.due(today: "2026-12-11")
        #expect(later.map(\.item.id) == ["T3", "T4"])
        #expect(later.allSatisfy { $0.kind == .expired })
        #expect(later.first { $0.item.id == "T3" }?.date == "2026-12-10")
        // a verification is never in the future, and an interval is n d, w or m
        #expect(throws: MutationError.self) { try m.edit("T1", ItemEdit(verified: "2026-11-11")) }
        #expect(throws: MutationError.self) { try m.edit("T1", ItemEdit(verified: "today", verifyEvery: "3y")) }
        // an item never verified never expires
        #expect(!later.contains { $0.item.id == "T1" || $0.item.id == "T2" })
    }

    @Test func theFieldsReadBack() throws {
        var (dir, m) = try scratch()
        defer { try? FileManager.default.removeItem(at: dir) }
        try m.setHold("T1", "hypotheses", until: "2026-12-15")
        try m.edit("T2", ItemEdit(verified: "2026-11-01", verifyEvery: "3m"))
        let store = try Store.load(dir)
        #expect(store.item("T1")?.holdUntil == "2026-12-15")
        #expect(store.item("T2")?.verified == "2026-11-01" && store.item("T2")?.verifyEvery == "3m")
    }
}
