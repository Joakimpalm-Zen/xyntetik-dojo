import Foundation
import Testing

/// No test changes this process's environment.
///
/// The tests of this package run in one process, many at a time. A variable that one test sets or
/// takes away is set or gone for every other test that runs meanwhile, and for every program they
/// start with the process's environment. And while one thread changes the environment, another that
/// reads it can read memory that was just replaced: the C library's environment is not safe to change
/// with other threads running.
///
/// A test that needs a variable set gives it to the program it starts, as that program's environment.
/// One that has to see what this process's own environment does runs that part in a process of its
/// own (`#expect(processExitsWith:)`), and may set what it likes there. The check below knows only
/// that much: a call is let through when the same test has begun such a part above it.
@Suite struct NoEnvironmentChangeTests {
    @Test func noTestChangesThisProcessesEnvironment() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let own = URL(fileURLWithPath: #filePath).lastPathComponent
        let folders = ["XHSCoreTests", "XHSLinuxTests", "XHSAppTests"].map { here.deletingLastPathComponent().appendingPathComponent($0) }
        // put together here so that this file does not hold the calls it looks for
        let calls = ["set", "unset", "put", "clear"].map { $0 + "env(" }
        var found: [String] = []
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where file.hasSuffix(".swift") && file != own {
                let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
                var inAProcessOfItsOwn = false
                for (number, line) in text.components(separatedBy: "\n").enumerated() {
                    if line.contains("@Test") { inAProcessOfItsOwn = false }
                    if line.contains("processExitsWith") { inAProcessOfItsOwn = true }
                    let code = line.components(separatedBy: "//").first ?? ""
                    for call in calls where !inAProcessOfItsOwn {
                        var rest = Substring(code)
                        while let at = rest.range(of: call) {
                            // the call itself, not a longer name that ends in it
                            let before = rest[..<at.lowerBound].last
                            if before.map({ !$0.isLetter && !$0.isNumber && $0 != "_" }) ?? true {
                                found.append("\(folder.lastPathComponent)/\(file):\(number + 1)")
                            }
                            rest = rest[at.upperBound...]
                        }
                    }
                }
            }
        }
        #expect(found.isEmpty, "the process's environment is changed here; give the variable to the program, or use a process of its own: \(found.joined(separator: ", "))")
    }
}
