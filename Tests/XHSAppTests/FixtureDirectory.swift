import Foundation

// On macOS Foundation can return the account's temporary folder even with
// TMPDIR set. Use the directory the suite will check for leftover files.
let fixtureDirectory = ProcessInfo.processInfo.environment["DOJO_TEST_TEMP"].map {
    URL(fileURLWithPath: $0, isDirectory: true)
} ?? FileManager.default.temporaryDirectory
