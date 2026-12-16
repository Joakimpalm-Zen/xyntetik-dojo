import Foundation
import Testing

/// No test here starts a program with Foundation's `Process`: `TestProgram` does it, with the core's
/// own launcher.
///
/// Why: on Linux, at the toolchain these tests are built with (Swift 6.4.3), every `Process.run()`
/// lists the process's open files (`findMaximumOpenFromProcSelfFD` in the Linux Foundation) and copies
/// each directory record's whole 256-byte name field from records that are as long as their names.
/// With more than some 1,350 files open the copy reads past the directory buffer, and where the next
/// page is not mapped the test run dies with signal 11. It did, twice, once on a hosted runner. The
/// tests of this package run in one process, so one test that holds many files open puts every
/// `Process.run()` of every other test at risk.
///
/// When this may go: the upstream source no longer copies the name field that way. Once the toolchain
/// this package is built with carries that change, on every machine that runs these tests, the check
/// can be removed; `TestProgram` stays the better way on macOS all the same.
@Suite struct NoFoundationProcessTests {
    @Test func noTestHereStartsAProgramWithFoundationsProcess() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        // The test targets that are built on Linux, where they run in one process. The Mac app's tests
        // are not: the fault is the Linux Foundation's.
        let folders = [here, here.deletingLastPathComponent().appendingPathComponent("XHSLinuxTests")]
        let own = URL(fileURLWithPath: #filePath).lastPathComponent
        // the type's name followed by "(", put together here so that this file does not hold it
        let call = "Process" + "("
        var found: [String] = []
        for folder in folders {
        for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where file.hasSuffix(".swift") && file != own {
            let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for (number, line) in text.components(separatedBy: "\n").enumerated() {
                // a call of the type itself, not of a longer name that ends in it
                var rest = Substring(line)
                while let at = rest.range(of: call) {
                    let before = rest[..<at.lowerBound].last
                    if before.map({ !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "." }) ?? true {
                        found.append("\(file):\(number + 1)")
                    }
                    rest = rest[at.upperBound...]
                }
            }
        }
        }
        #expect(found.isEmpty, "Foundation's Process is started here; use TestProgram: \(found.joined(separator: ", "))")
    }
}
