import Foundation
@testable import BockaCore

func importing(_ text: String, commit: String = "abc123") throws -> ImportResult {
    try Importer.run(source: Array(text.utf8), commit: commit)
}

func store(of result: ImportResult) -> Store {
    Store(items: result.items, notes: result.notes)
}

extension ImportResult {
    func item(_ id: String) -> Item? { items.first { $0.id == id } }

    func entries(_ category: Ambiguity.Category) -> [Ambiguity] {
        ambiguities.filter { $0.category == category }
    }

    /// The acceptance test, on a store written to disk and read back.
    func accountingFromDisk(source: String) throws -> Accounting {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try write(to: dir)
        return Accounting.verify(try Store.load(dir), source: Array(source.utf8))
    }
}

/// Each fixture already removes its scratch root. Keep its test locks there too, so direct
/// `swift test` runs never create lock files in the user's cache.
func testMutator(dir: URL, actor: String = "cli", today: @escaping () -> String = Mutator.utcDate,
                 now: @escaping () -> String = Mutator.utcTimestamp) throws -> Mutator {
    try Mutator(dir: dir, actor: actor, today: today, now: now,
                lockDirectory: dir.appendingPathComponent(".test-locks"))
}
