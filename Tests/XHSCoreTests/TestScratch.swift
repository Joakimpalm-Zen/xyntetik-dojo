import Foundation

/// A suite instance or a test fixture owns this path for its lifetime.
/// Tests of missing files must be able to start with no directory at all.
final class TestScratch {
    let url: URL

    init(_ name: String) {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
    }

    deinit { try? FileManager.default.removeItem(at: url) }
}
