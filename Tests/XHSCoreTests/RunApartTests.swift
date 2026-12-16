import Foundation
import Testing

/// A test whose pass depends on the main queue getting a turn in time runs in a process of its own.
///
/// The tests of this package run in one process, and the ones on the main actor run one after another
/// on the main thread without the main queue getting a turn in between: when one ends, the next ready
/// one begins on the same call. To the main queue that whole row is one block. On a three-core hosted
/// machine it lasted 16 to 70 seconds, and it grows with every main-actor test that is added. A bus
/// server lives on the main queue (its listener, its request deadline, and on macOS its timers), so a
/// test that starts one and then waits for an answer, a close or a relay within some bound was waiting
/// for the row to end: the request-deadline tests and the relay tests failed together in one hosted run
/// in three. Longer patience is no repair, since the row has no upper bound.
///
/// THE RULE, for whoever writes the next such test. If the test starts a bus server, or otherwise needs
/// the main queue to run something of its own within a bound:
///
///     @Test func theThing() async {
///         await #expect(processExitsWith: .success) { try await MySuite().theThingApart() }
///     }
///
///     func theThingApart() async throws {
///         // the test itself, with its expectations as usual: a failed one is reported by the test above
///     }
///
/// The part with the body is a method whose name ends in `Apart`, and so is any helper that starts a
/// server. In the child process nothing else runs, the main queue is free, and half a second is half a
/// second. The check below reads the test sources and fails on a bus server made anywhere else, and on
/// an `Apart` method called from anywhere but a child process or another `Apart` method.
@Suite struct RunApartTests {
    @Test func aBusServerIsStartedOnlyInAProcessOfItsOwn() throws {
        let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let own = URL(fileURLWithPath: #filePath).lastPathComponent
        let folders = [here, here.deletingLastPathComponent().appendingPathComponent("XHSLinuxTests")]
        // put together here so that this file does not hold what it looks for
        let server = "BusServer" + "(port", child = "processExits" + "With", suffix = "Apart"
        var found: [String] = []
        for folder in folders where FileManager.default.fileExists(atPath: folder.path) {
            for file in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() where file.hasSuffix(".swift") && file != own {
                let text = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
                var function = "", inAChild = false
                for (number, line) in text.components(separatedBy: "\n").enumerated() {
                    let code = line.components(separatedBy: "//").first ?? ""
                    var declares: String?
                    if let at = code.range(of: "func ") {
                        let name = code[at.upperBound...].prefix { $0.isLetter || $0.isNumber || $0 == "_" }
                        if !name.isEmpty {
                            declares = String(name)
                            function = String(name)
                            inAChild = false
                        }
                    }
                    if code.contains(child) { inAChild = true }
                    let apart = function.hasSuffix(suffix) || inAChild
                    if code.contains(server), !apart {
                        found.append("\(file):\(number + 1) starts a bus server in \(function.isEmpty ? "no function" : function)")
                    }
                    // a call of a method that is meant for a child process only
                    var rest = Substring(code)
                    while let at = rest.range(of: suffix + "(") {
                        let before = rest[..<at.lowerBound]
                        let name = String(before.reversed().prefix { $0.isLetter || $0.isNumber || $0 == "_" }.reversed()) + suffix
                        if name != declares, !apart { found.append("\(file):\(number + 1) calls \(name) from \(function), outside a child process") }
                        rest = rest[at.upperBound...]
                    }
                }
            }
        }
        #expect(found.isEmpty, """
            a test that needs the main queue in time must run in a process of its own (see the rule at the top of \(own)):
            \(found.joined(separator: "\n"))
            """)
    }
}
