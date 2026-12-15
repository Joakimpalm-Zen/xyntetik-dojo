import Foundation
import Testing
@testable import XHSCore

/// D78: whether a local override can be used is decided twice, by tools/runner-start.sh as it starts Runner and by
/// the picker before that. The same files go to both here, and both must give the same verdict. The script is asked
/// with --pick, which serves nothing, with stand-ins for Runner and curl, so nothing is fetched either.
@Suite struct OverrideVerdictTests {
    /// `FILE` is a file that is there, `DIR` a folder; the bytes otherwise as they are written to the override.
    static let cases: [(String, usable: Bool)] = [
        ("file=FILE\n", true), ("file=FILE", true), ("# a comment\n\nfile=FILE\nargs=-c 32768 --kv q8\nenv=A_1=x B=\n", true),
        ("file=/nowhere.gguf\nfile=FILE\n", true), ("file=FILE WITH SPACE\n", true), ("file=LINK\n", true),
        ("file=FILE\nargs=\nenv=\n", true), ("file=FILE\nargs=-c\t8192 * $(echo x)\n", true), ("file=FILE\nargs=--port=9\n", true),
        ("# typed on Windows\r\nfile=FILE\n", true), ("# caf\u{e9}\nfile=FILE\n", true), ("LATIN1file=FILE\n", true),
        ("file=FILE\nargs=-c 1\u{a0}--port 9\n", true), ("file=FILE\nenv=_=1 A=b=c\n", true),
        ("", false), ("\n\n", false), ("# only a comment\n", false), ("args=-c 1\n", false), ("file=\n", false),
        ("file=model.gguf\n", false), ("file=~/model.gguf\n", false), ("file=/nowhere.gguf\n", false), ("file=DIR\n", false),
        ("file=FILE \n", false), ("file=FILE\r\n", false), (" file=FILE\n", false), ("File=FILE\n", false), ("=FILE\n", false),
        ("file=FILE\nmodel=x\n", false), ("file=FILE\njust words\n", false), ("file=FILE\n # indented\n", false),
        ("file=FILE\nargs=-m x\n", false), ("file=FILE\nargs=-c 1\t--port 9\n", false), ("file=FILE\nargs=--tray off\n", false),
        ("file=FILE\nargs=--hf a\n", false), ("file=FILE\nenv=1A=x\n", false), ("file=FILE\nenv=A-B=1\n", false),
        ("file=FILE\nenv=A\n", false), ("file=FILE\nenv==x\n", false), ("file=FILE\nenv=\u{c9}T=1\n", false),
    ]

    @Test func theStartScriptAndThePickerAgree() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("dojo-verdict-\(UUID().uuidString)")
        let home = root.appendingPathComponent("runner"), bin = root.appendingPathComponent("bin")
        for folder in [home, bin] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("a.gguf"), spaced = root.appendingPathComponent("a b.gguf"), link = root.appendingPathComponent("l.gguf")
        for url in [file, spaced] { try Data("GGUF".utf8).write(to: url) }
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        try writeScript(bin.appendingPathComponent("runner"), "echo 'runner 0.0 (stand-in)'")
        try writeScript(bin.appendingPathComponent("curl"), "exit 7")
        let script = repoRoot.appendingPathComponent("tools/runner-start.sh").path
        let results: [(String, Bool, Int32, String, RunnerLocalOverride.Note?)] = try await awayFromTheTests {
            try Self.cases.map { text, usable in
                var bytes = Data()
                if text.hasPrefix("LATIN1") { bytes += Data("# caf".utf8) + [0xE9, 0x0A] }
                bytes += Data(text.replacingOccurrences(of: "LATIN1", with: "").replacingOccurrences(of: "FILE WITH SPACE", with: spaced.path)
                    .replacingOccurrences(of: "FILE", with: file.path).replacingOccurrences(of: "LINK", with: link.path)
                    .replacingOccurrences(of: "DIR", with: root.path).utf8)
                try bytes.write(to: home.appendingPathComponent("local"))
                let errors = root.appendingPathComponent("errors").path
                guard let child = Launcher.Detached("/bin/sh", [script, "--pick"], environment: ["PATH": bin.path + ":/usr/bin:/bin:/usr/sbin:/sbin",
                                                    "HOME": root.path, "DOJO_RUNNER_HOME": home.path], errors: errors) else { throw CocoaError(.executableLoad) }
                _ = child.output.readDataToEndOfFile()
                child.outputEnded()
                let status = child.exitCode()
                return (text, usable, status, (try? String(contentsOfFile: errors, encoding: .utf8)) ?? "", RunnerLocalOverride.note(in: home))
            }
        }
        #expect(results.count == Self.cases.count)
        for (text, usable, status, said, note) in results {
            // 6 is the script's status for an override it refuses; any other failure says nothing about the file.
            #expect(status == (usable ? 0 : 6), "the script on \(text.debugDescription): status \(status), \(said)")
            #expect(note?.warns == !usable, "the picker on \(text.debugDescription): \(note?.text ?? "nothing said")")
        }
    }
}
