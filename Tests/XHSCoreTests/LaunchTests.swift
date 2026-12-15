import Foundation
import Testing
@testable import XHSCore

@Suite struct LaunchTests {
    let home = "/home/tester"

    @Test func shellQuoting() {
        #expect(Shell.quote("plain-word_1.2") == "plain-word_1.2")
        #expect(Shell.quote("") == "''")
        #expect(Shell.quote("it's") == #"'it'\''s'"#)
        let tricky = #"a 'b' "c" $HOME `x` \ ; & | * ? [ ] ( ) < > ~ !"#
        #expect(shellArgs(Shell.quote(tricky)) == [tricky])
    }

    @Test func tomlStrings() {
        #expect(Shell.toml(#"say "hi" \ now"#) == #""say \"hi\" \\ now""#)
        #expect(Shell.toml("a\nb") == #""a\nb""#)
    }

    @Test func localClaudeRunsInLoginShellWithHooksAndShim() throws {
        let plan = Launcher.plan(kind: .claude, paneName: "claude-1", host: nil, port: 7788, token: "tok",
                                 runnerModel: nil, loginShell: "/bin/zsh")
        #expect(plan.executable == "/bin/zsh")
        #expect(Array(plan.args.prefix(3)) == ["-l", "-i", "-c"])
        #expect(plan.environment == ["DOJO_PANE": "claude-1", "DOJO_PORT": "7788", "DOJO_TOKEN": "tok"])
        let argv = shellArgs(plan.args[3], home: home)
        #expect(argv.prefix(4) == ["env", "PATH=/home/tester/.dojo/bin:/usr/bin:/bin", "claude", "--settings"])
        let settings = try #require(argv.firstIndex(of: "--settings"))
        let parsed = try JSONSerialization.jsonObject(with: Data(argv[settings + 1].utf8)) as! NSDictionary
        #expect(parsed["theme"] as? String == "light")
        #expect(parsed == Launcher.claudeSettings(port: 7788) as NSDictionary)
        let mcp = try #require(argv.firstIndex(of: "--mcp-config"))
        #expect(mcp == argv.count - 2)
        let server = try JSONSerialization.jsonObject(with: Data(argv[mcp + 1].utf8)) as! NSDictionary
        #expect(server == Launcher.claudeMCP() as NSDictionary)
        let prompt = try #require(argv.firstIndex(of: "--append-system-prompt"))
        #expect(argv[prompt + 1] == PeerRule.launchPrompt(paneName: "claude-1"))
    }

    @Test func remotePaneTunnelsTheBusOverSSH() throws {
        let plan = Launcher.plan(kind: .codex, paneName: "codex-2", host: "user@box", port: 7788, token: "tok",
                                 runnerModel: nil, loginShell: "/bin/zsh")
        let ssh = shellArgs(plan.args[3], home: home)
        #expect(Array(ssh.prefix(9)) == ["ssh", "-t", "-R", "7788:127.0.0.1:7788", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3", "user@box"])
        #expect(ssh.count == 10)
        // On the remote host: the login shell, then the pane's check of its way to the bus (D35.2), then env
        // with the pane's variables, then the harness.
        let remote = shellArgs(ssh[9], home: "/remote/home")
        #expect(Array(remote.prefix(4)) == ["/bin/remote-shell", "-l", "-i", "-c"])
        #expect(reachArgs(remote[4], home: "/remote/home") == ["env", "DOJO_PANE=codex-2", "DOJO_PORT=7788", "DOJO_TOKEN=tok",
                                                               "PATH=/remote/home/.dojo/bin:/usr/bin:/bin", "/bin/sh", "-c", Launcher.reachCheck])
        let harness = harnessArgs(remote[4], home: "/remote/home")
        #expect(Array(harness.prefix(6)) == ["env", "DOJO_PANE=codex-2", "DOJO_PORT=7788", "DOJO_TOKEN=tok",
                                             "PATH=/remote/home/.dojo/bin:/usr/bin:/bin", "codex"])
        #expect(Array(harness[6...7]) == ["--dangerously-bypass-hook-trust", "-c"])
        #expect(harness[8] == "developer_instructions=" + Shell.toml(PeerRule.launchPrompt(paneName: "codex-2")))
        // the tick reaches a host the same way
        let ticked = Launcher.plan(kind: .codex, paneName: "codex-2", host: "user@box", port: 7788, token: "tok",
                                   runnerModel: nil, loginShell: "/bin/zsh", unrestricted: true)
        let tickedHarness = harnessArgs(shellArgs(shellArgs(ticked.args[3], home: home)[9], home: "/remote/home")[4],
                                        home: "/remote/home")
        #expect(Array(tickedHarness[6...8]) == ["--yolo", "--dangerously-bypass-hook-trust", "-c"])
    }

    @Test func remoteUsesTheConfiguredPort() {
        let plan = Launcher.plan(kind: .pi, paneName: "pi-1", host: "box", port: 9001, token: "t",
                                 runnerModel: nil, loginShell: "/bin/bash")
        #expect(shellArgs(plan.args[3]).prefix(4) == ["ssh", "-t", "-R", "9001:127.0.0.1:9001"])
    }

    @Test func piUsesRunnerProviderAndTheFirstModel() throws {
        let local = Launcher.plan(kind: .pi, paneName: "pi-1", host: nil, port: 7788, token: "t",
                                  runnerModel: "qwen3-8b", loginShell: "/bin/zsh")
        let argv = shellArgs(local.args[3], home: home)
        #expect(Array(argv[2...7]) == ["pi", "-e", "/home/tester/.dojo/dojo-pi.ts", "--provider", "runner", "--model"])
        #expect(argv[8] == "qwen3-8b")
        // Tools are passed explicitly: the owner's pi settings may turn them all off, and dojo needs bash.
        let tools = try #require(argv.firstIndex(of: "--tools"))
        #expect(argv[tools + 1] == "read,bash,edit,write")
        // Full-screen layout, whatever the owner's tuiMode setting says: the composer sits at the bottom.
        let mode = try #require(argv.firstIndex(of: "--tui-mode"))
        #expect(argv[mode + 1] == "fullscreen")
        let remote = Launcher.harnessWords(kind: .pi, paneName: "pi-1", port: 7788, runnerModel: nil)
        #expect(remote.contains(.literal("--tools")))
    }

    @Test func remotePiDiscoversOnTheHostBeforeChoosingTheProvider() throws {
        // Run the host's actual last command. Stand in only for the HTTP server and pi.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let pi = root.appendingPathComponent(".dojo/bin/pi")
        try FileManager.default.createDirectory(at: pi.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nprintf '%s\\0' \"$@\"\n".write(to: pi, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pi.path)
        let plan = Launcher.plan(kind: .pi, paneName: "pi-1", host: "box", port: 7788, token: "t",
                                 runnerModel: nil, loginShell: "/bin/bash", session: "resume-me",
                                 runnerURL: "http://127.0.0.1:18080/v1")
        let remote = try #require(shellArgs(plan.args[3]).last)
        let inner = try #require(shellArgs(remote).last)
        let args = harnessArgs(inner, home: root.path)
        let harness = #"""
        import subprocess, sys, threading
        from http.server import BaseHTTPRequestHandler, HTTPServer
        class Server(BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200 if self.path == "/v1/models" else 404)
                self.end_headers()
                self.wfile.write(sys.argv[1].encode())
        with HTTPServer(("127.0.0.1", 0), Server) as server:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            command = [arg.replace(":18080/v1", ":"+str(server.server_port)+"/v1") for arg in sys.argv[2:]]
            sys.exit(subprocess.call(command))
        """#
        func run(_ body: String) throws -> (Int32, [String]) {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-c", harness, body] + args
            process.environment = ["PATH": root.path + ":/usr/bin:/bin", "HOME": root.path]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self).components(separatedBy: "\0"))
        }
        let (code, words) = try run(#"{"data":[{},{"id":"a $(echo b) 'c'"},{"id":"later"}]}"#)
        #expect(code == 0)
        for (flag, value) in [("--model", "a $(echo b) 'c'"), ("--provider", "runner"),
                              ("--session-id", "resume-me"), ("--tools", "read,bash,edit,write")] {
            let index = try #require(words.firstIndex(of: flag))
            #expect(words[index + 1] == value)
        }
        for body in [#"{"data":[]}"#, "bad json"] {
            let (code, lines) = try run(body)
            #expect(code != 0)
            #expect(lines.count == 1 && lines[0].contains("Runner is not answering at http://127.0.0.1:"))
        }
    }

    @Test func windowsHostRunsTheSameInnerCommandInMsysBash() throws {
        let posix = Launcher.plan(kind: .claude, paneName: "claude-3", host: "me@box", port: 7788, token: "tok",
                                  runnerModel: nil, loginShell: "/bin/zsh")
        let windows = Launcher.plan(kind: .claude, paneName: "claude-3", host: "me@box", port: 7788, token: "tok",
                                    runnerModel: nil, loginShell: "/bin/zsh", remoteShell: .windows)
        let ssh = shellArgs(windows.args[3], home: home)
        #expect(Array(ssh.prefix(9)) == ["ssh", "-t", "-R", "7788:127.0.0.1:7788", "-o", "ServerAliveInterval=30", "-o", "ServerAliveCountMax=3", "me@box"])
        #expect(ssh.count == 10)
        let remote = ssh[9]
        let head = #"set MSYS2_PATH_TYPE=inherit&& C:\msys64\usr\bin\bash.exe -lc "eval \"$^(echo "#
        let tail = #" ^| base64 -d^)\"""#
        #expect(remote.hasPrefix(head))
        #expect(remote.hasSuffix(tail))
        // cmd.exe sees no quote, pipe, percent or parenthesis from the harness line: it travels as base64.
        let payload = remote.dropFirst(head.count).dropLast(tail.count)
        #expect(!payload.isEmpty)
        #expect(payload.allSatisfy { $0.isLetter || $0.isNumber || "+/=".contains($0) })
        // bash.exe then runs the line a POSIX host's login shell gets: the same words, quoted the POSIX way
        // here and the way fish also reads there (D32).
        let posixInner = shellArgs(shellArgs(posix.args[3], home: home)[9], home: "/remote/home")[4]
        let windowsInner = try #require(Launcher.windowsInnerCommand(remote))
        #expect(harnessArgs(windowsInner, home: "/c/Users/me") == harnessArgs(posixInner, home: "/c/Users/me"))
        // the check is the same but for the shell that reads it: by its full path on a POSIX host
        let windowsCheck = try #require(reachArgs(windowsInner, home: "/c/Users/me"))
        let posixCheck = try #require(reachArgs(posixInner, home: "/c/Users/me"))
        #expect(windowsCheck.filter { $0 != "sh" } == posixCheck.filter { $0 != "/bin/sh" })
        #expect(windowsCheck.contains("sh") && posixCheck.contains("/bin/sh"))
        #expect(windowsCheck.last == Launcher.reachCheck)
        let harness = harnessArgs(windowsInner, home: "/c/Users/me")
        #expect(Array(harness.prefix(6)) == ["env", "DOJO_PANE=claude-3", "DOJO_PORT=7788", "DOJO_TOKEN=tok",
                                             "PATH=/c/Users/me/.dojo/bin:/usr/bin:/bin", "claude"])
        let settings = try #require(harness.firstIndex(of: "--settings"))
        let parsed = try JSONSerialization.jsonObject(with: Data(harness[settings + 1].utf8)) as! NSDictionary
        #expect(parsed["theme"] as? String == "light")
    }

    @Test func remoteShellProbe() {
        #expect(RemoteShell.detect(probeOutput: "Windows_NT \r\n") == .windows)
        #expect(RemoteShell.detect(probeOutput: "%OS%\n") == .posix)
        #expect(RemoteShell.detect(probeOutput: "") == .posix)
        #expect(shellArgs(Shell.line(Launcher.probeWords(host: "me@box")))
                == ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "me@box", "echo %OS% %DOJO_MSYS2_BASH%"])
    }

    @Test func remoteSmokeShellGoesOverSSH() {
        let plan = Launcher.plan(kind: .shell, paneName: "shell-1", host: "box", port: 7799, token: "t",
                                 runnerModel: nil, loginShell: "/bin/zsh")
        #expect(plan.executable == "/bin/zsh")
        let ssh = shellArgs(plan.args[3], home: home)
        #expect(Array(ssh.prefix(2)) == ["ssh", "-t"])
        #expect(shellArgs(shellArgs(ssh[9], home: "/remote/home")[4], home: "/remote/home").suffix(3) == ["/bin/sh", "-c", "echo ok"])
    }

    @Test func panesStartInTheChosenFolder() {
        let local = Launcher.plan(kind: .claude, paneName: "claude-1", host: nil, port: 7788, token: "t",
                                  runnerModel: nil, loginShell: "/bin/zsh", directory: "/home/tester/repo")
        #expect(local.directory == "/home/tester/repo")
        #expect(Launcher.plan(kind: .claude, paneName: "c", host: nil, port: 1, token: "t", runnerModel: nil,
                              loginShell: "/bin/zsh", directory: "").directory == nil)
        let remote = Launcher.plan(kind: .codex, paneName: "codex-1", host: "box", port: 7788, token: "t",
                                   runnerModel: nil, loginShell: "/bin/zsh", directory: "/srv/it's here")
        #expect(remote.directory == nil)
        let inner = shellArgs(shellArgs(remote.args[3], home: home)[9], home: "/remote/home")[4]
        // quoted so that fish reads it as sh does (D32): the apostrophe stands in double quotes
        // then the pane's check of its way to the bus, then the harness
        #expect(inner.hasPrefix(#"cd '/srv/it'"'"'s here' && env "#))
        #expect(inner.components(separatedBy: " && exec env ").count == 2)
        let windows = Launcher.plan(kind: .codex, paneName: "codex-1", host: "me@box", port: 7788, token: "t",
                                    runnerModel: nil, loginShell: "/bin/zsh", remoteShell: .windows, directory: #"C:\Users\me\repo"#)
        let windowsInner = Launcher.windowsInnerCommand(shellArgs(windows.args[3], home: home)[9]) ?? ""
        #expect(windowsInner.hasPrefix(#"cd 'C:\Users\me\repo' && env "#))
        #expect(windowsInner.components(separatedBy: " && exec env ").count == 2)
    }

    @Test func recentHostsRememberTheLatestFirst() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dojo-hosts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(RecentHosts.load(file) == [])
        #expect(RecentHosts.remember("me@box", in: file) == ["me@box"])
        #expect(RecentHosts.remember("lab", in: file) == ["lab", "me@box"])
        #expect(RecentHosts.remember("me@box", in: file) == ["me@box", "lab"])
        #expect(RecentHosts.load(file) == ["me@box", "lab"])
        for i in 0..<20 { RecentHosts.remember("h\(i)", in: file) }
        #expect(RecentHosts.load(file).count == RecentHosts.limit)
        try "  \n-bad\nok-host\n\n".write(to: file, atomically: true, encoding: .utf8)
        #expect(RecentHosts.load(file) == ["ok-host"])
        RecentHosts.remember("/Users/me/repo", in: file, valid: RecentHosts.isFolder)
        #expect(RecentHosts.load(file, valid: RecentHosts.isFolder) == ["/Users/me/repo", "-bad", "ok-host"])
    }

    @Test func aContainedEnvironmentHasNoWayToTheOwnersHome() {
        let base = ["HOME": "/Users/me", "ZDOTDIR": "/Users/me/zsh", "XDG_CONFIG_HOME": "/Users/me/.config", "XDG_DATA_HOME": "/Users/me/.data",
                    "DOJO_RUNNER_HOME": "/Users/me/.dojo/runner", "TERM": "x", "PATH": "/Users/me/.dojo/bin:/usr/bin:/Users/me/.dojo:/Users/me/.dojo2/bin:/bin"]
        let env = Launcher.contained(base, home: "/tmp/h", real: "/Users/me")
        #expect(env["HOME"] == "/tmp/h")
        #expect(env["CFFIXED_USER_HOME"] == "/tmp/h")
        #expect(env["ZDOTDIR"] == nil)
        #expect(env["XDG_CONFIG_HOME"] == nil)
        #expect(env["XDG_DATA_HOME"] == nil)
        #expect(env["DOJO_RUNNER_HOME"] == nil)
        #expect(env["PATH"] == "/usr/bin:/Users/me/.dojo2/bin:/bin")
        #expect(env["TERM"] == "x")
    }

    @Test func paneEnvironmentDropsWhatAClaudeSessionHandsDown() {
        let base = ["PATH": "/usr/bin", "CLAUDECODE": "1", "CLAUDE_CODE_CHILD_SESSION": "1", "CLAUDE_CODE_SESSION_ID": "s",
                    "CLAUDE_PID": "7", "LANG": "sv_SE.UTF-8", "HOME": "/home/tester"]
        let env = Launcher.paneEnvironment(from: base, adding: ["DOJO_TOKEN": "tok"])
        #expect(env.keys.filter { $0.hasPrefix("CLAUDE") }.isEmpty)
        #expect(env["PATH"] == "/usr/bin")
        #expect(env["LANG"] == "sv_SE.UTF-8")
        #expect(env["TERM"] == "xterm-256color")
        #expect(env["DOJO_TOKEN"] == "tok")
        #expect(Launcher.paneEnvironment(from: [:], adding: [:])["LANG"] == "en_US.UTF-8")
    }

    @Test func smokeShellPlan() {
        let plan = Launcher.plan(kind: .shell, paneName: "shell-1", host: nil, port: 7788, token: "t",
                                 runnerModel: nil, loginShell: "/bin/zsh")
        #expect(plan.executable == "/bin/sh")
        #expect(plan.args == ["-c", "read line; echo \"ok $line\""])
    }

    @Test func runnerModelsResponse() {
        let data = Data(#"{"object":"list","data":[{"id":"gemma-4-12b","object":"model"},{"id":"other"}]}"#.utf8)
        #expect(Launcher.firstModelID(data) == "gemma-4-12b")
        #expect(Launcher.firstModelID(Data(#"{"data":[]}"#.utf8)) == nil)
        #expect(Launcher.firstModelID(Data("nope".utf8)) == nil)
    }

    @Test func theServerOnRunnersPortIsNamed() {
        let runner = Launcher.served(Data(#"{"data":[{"id":"gemma","object":"model","owned_by":"runner"}]}"#.utf8))
        #expect(runner == Launcher.Served(model: "gemma", ownedBy: "runner"))
        #expect(runner?.isRunner == true && runner?.serverName == "Runner")
        let llama = Launcher.served(Data(#"{"data":[{"id":"kolibri.gguf","object":"model","owned_by":"llamacpp"}]}"#.utf8))
        #expect(llama?.isRunner == false && llama?.serverName == "llama-server")
        #expect(Launcher.served(Data(#"{"data":[{"id":"m"}]}"#.utf8))?.serverName == "a local server (not Runner)")
        #expect(Launcher.served(Data(#"{"data":[{"id":"m","owned_by":"vllm"}]}"#.utf8))?.serverName == "vllm (not Runner)")
        #expect(Launcher.served(Data(#"{"data":[]}"#.utf8)) == nil)
    }
}

@Suite struct SnippetTests {
    func snippet(_ name: String) throws -> String {
        try String(contentsOf: repoRoot.appendingPathComponent("tools/snippets/\(name)"), encoding: .utf8)
    }

    @Test func claudeSnippetsMatchWhatTheAppPasses() throws {
        let settings = try JSONSerialization.jsonObject(with: Data(try snippet("claude-settings.json").utf8)) as! NSDictionary
        #expect(settings == Launcher.claudeSettings(port: Launcher.defaultPort) as NSDictionary)
        let mcp = try JSONSerialization.jsonObject(with: Data(try snippet("claude-mcp.json").utf8)) as! NSDictionary
        #expect(mcp == Launcher.claudeMCP() as NSDictionary)
    }

    @Test func instructionSnippetsCarryThePeerRule() throws {
        for name in ["CLAUDE.md-snippet.md", "codex-AGENTS.md-snippet.md", "pi-APPEND_SYSTEM.md"] {
            #expect(try snippet(name).contains(PeerRule.text), "\(name)")
        }
    }

    @Test func noEmDashesInShippedText() throws {
        #expect(!PeerRule.text.contains("\u{2014}"))
        for name in ["CLAUDE.md-snippet.md", "codex-AGENTS.md-snippet.md", "pi-APPEND_SYSTEM.md"] {
            #expect(try !snippet(name).contains("\u{2014}"))
        }
    }

    @Test func aRunnerPaneRunsTheStartScript() {
        let line = Shell.line(Launcher.harnessWords(kind: .runner, paneName: "runner-1", port: 7788, runnerModel: nil))
        #expect(line == "/bin/sh \"$HOME/.dojo/runner-start.sh\"")
        #expect(PaneNames.next(for: .runner, taken: []) == "runner-1")
    }

    @Test func theFitsFileParses() {
        let text = "bolt\tnvidia/Bolt-4GB:Nemotron-Bolt-Q4_K_M\t-c 16384 --kv q8 --mlock\t2.97\nbad line\nq4\tb/Q-GGUF:Q_Q4_K_M\t-c 16384 --mlock\t2.40\n"
        let fits = RunnerFit.parse(text)
        #expect(fits.map(\.id) == ["bolt", "q4"])
        #expect(fits[0].spelling == "nvidia/Bolt-4GB:Nemotron-Bolt-Q4_K_M")
        #expect(fits[0].flags == "-c 16384 --kv q8 --mlock")
        #expect(fits[0].stem == "Nemotron-Bolt-Q4_K_M")
        #expect(RunnerFit.parse("").isEmpty)
    }

    @Test func aRemoteFolderWithATildeIsLeftToTheRemoteShell() {
        #expect(Shell.homeQuoted("~") == "~")
        #expect(Shell.homeQuoted("~/my repo") == "~/" + Shell.quote("my repo"))
        #expect(Shell.homeQuoted("/srv/x") == Shell.quote("/srv/x"))
        let plan = Launcher.plan(kind: .claude, paneName: "claude-1", host: "me@box", port: 7788, token: "t",
                                 runnerModel: nil, loginShell: "/bin/zsh", directory: "~/repo")
        #expect(plan.args.last?.contains("cd ~/" + Shell.quote("repo") + " && ") == true)
        #expect(Launcher.probeNote(error: "ssh: connect to host box port 22: No route to host\n").hasPrefix("The host did not answer the shell probe (ssh: connect to host box port 22: No route to host); assuming a POSIX shell."))
    }

    // D21.1: a pane keeps the harness's own permission prompts unless the owner ticks "Skip permission
    // prompts". Until then the default ran Claude and Codex without them.
    private let bypasses: [ShellWord] = [.literal("--dangerously-skip-permissions"), .literal("--yolo"),
                                         .literal("--dangerously-bypass-approvals-and-sandbox")]

    private func words(_ kind: HarnessKind, unrestricted: Bool, session: String? = nil) -> [ShellWord] {
        Launcher.harnessWords(kind: kind, paneName: "\(kind)-1", port: 7788, runnerModel: nil,
                              unrestricted: unrestricted, session: session)
    }

    @Test func aPaneKeepsEachHarnesssOwnPromptsUnlessTicked() {
        for kind in HarnessKind.allCases {
            let plain = Launcher.harnessWords(kind: kind, paneName: "\(kind)-1", port: 7788, runnerModel: nil)
            #expect(!plain.contains { bypasses.contains($0) }, "\(kind) skips its prompts by default")
            #expect(plain == words(kind, unrestricted: false), "the default is the unticked form")
        }
        let claude = words(.claude, unrestricted: false)
        #expect(claude.contains(.literal("--mcp-config")))
        let codex = words(.codex, unrestricted: false)
        #expect(codex.contains(.literal("--dangerously-bypass-hook-trust")), "Dojo's state hooks are trusted either way")
    }

    @Test func theTickSkipsThePromptsOfEachHarnessThatHasThem() {
        #expect(Array(words(.claude, unrestricted: true).prefix(2)) == [.literal("claude"), .literal("--dangerously-skip-permissions")])
        #expect(Array(words(.codex, unrestricted: true).prefix(2)) == [.literal("codex"), .literal("--yolo")])
        let resumed = words(.codex, unrestricted: true, session: "019a2b3c-0000-7000-8000-000000000000")
        #expect(resumed.contains(.literal("--dangerously-bypass-approvals-and-sandbox")))
        #expect(!words(.codex, unrestricted: false, session: "019a2b3c-0000-7000-8000-000000000000")
                    .contains(.literal("--dangerously-bypass-approvals-and-sandbox")))
    }

    /// D38: the Antigravity CLI. Its --settings takes no hooks ("unknown setting") and it has no flag for a
    /// system prompt, so the pane's peer rule goes into its environment, where the SessionStart hook of Dojo's
    /// plugin hands it to agy (`dojo hook agy`). Its --settings does take a status line, for this session
    /// only: Dojo's own command, which reports a permission dialog to the bus. A conversation is resumed by
    /// its id, the tick is agy's own flag.
    @Test func agyGetsThePeerRuleThroughItsEnvironmentAndResumesByConversation() throws {
        let plan = Launcher.plan(kind: .agy, paneName: "agy-1", host: nil, port: 7788, token: "tok",
                                 runnerModel: nil, loginShell: "/bin/zsh")
        #expect(plan.executable == "/bin/zsh")
        #expect(plan.environment == ["DOJO_PANE": "agy-1", "DOJO_PORT": "7788", "DOJO_TOKEN": "tok"])
        let rule = "DOJO_PEER_RULE=" + PeerRule.launchPrompt(paneName: "agy-1")
        let settings = Launcher.json(Launcher.agySettings())
        // agy starts from the pane's foot, by way of sh: a fresh agy draws from its cursor down (D38 follow-up);
        // DOJO_HARNESS marks the pane's own agy, the one the plugin reports for
        let foot = ["DOJO_HARNESS=agy", "/bin/sh", "-c", Launcher.agyFootStart, "sh"]
        #expect(shellArgs(plan.args[3]) == ["env", "PATH=/home/tester/.dojo/bin:/usr/bin:/bin", rule] + foot + ["agy", "--settings", settings])
        let parsed = try JSONSerialization.jsonObject(with: Data(settings.utf8)) as! NSDictionary
        #expect(parsed == ["statusLine": ["type": "command", "command": #"python3 "$HOME/.dojo/dojo-mcp.py" statusline agy"#]] as NSDictionary)
        let id = "d38d38d3-8d38-4d38-8d38-d38d38d38d38"
        let start: [ShellWord] = [.literal(rule)] + foot.map { .literal($0) } + [.literal("agy")]
        let tail: [ShellWord] = [.literal("--settings"), .literal(settings)]
        #expect(words(.agy, unrestricted: false, session: id) == start + [.literal("--conversation"), .literal(id)] + tail)
        #expect(words(.agy, unrestricted: true) == start + [.literal("--dangerously-skip-permissions")] + tail)
        #expect(words(.agy, unrestricted: true, session: id)
                    == start + [.literal("--conversation"), .literal(id), .literal("--dangerously-skip-permissions")] + tail)
        // on a host the same words, after the pane's check of its way to the bus
        #expect(Launcher.reportsHooks.contains(.agy))
        let remote = Launcher.plan(kind: .agy, paneName: "agy-2", host: "user@box", port: 7788, token: "tok",
                                   runnerModel: nil, loginShell: "/bin/zsh")
        let inner = shellArgs(shellArgs(remote.args[3])[9], home: "/remote/home")[4]
        #expect(reachArgs(inner, home: "/remote/home")?.last == Launcher.reachCheck)
        #expect(Array(harnessArgs(inner, home: "/remote/home").suffix(9))
                    == ["DOJO_PEER_RULE=" + PeerRule.launchPrompt(paneName: "agy-2")] + foot + ["agy", "--settings", settings])
    }

    @Test func agyIsInThePickerWithItsOwnPrompts() {
        #expect(HarnessKind.pickable == [.claude, .codex, .pi, .agy, .deshi])
        #expect(HarnessKind.agy.title == "Antigravity" && HarnessKind.agy.isAgent)
        #expect(PaneNames.next(for: .agy, taken: ["agy-1"]) == "agy-2")
        #expect(Permissions.canAsk(.agy))
        #expect(!Permissions.unrestricted(.agy, ticked: false) && Permissions.unrestricted(.agy, ticked: true))
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("unrestricted-\(UUID().uuidString)")
        #expect(Permissions.remember(.agy, ticked: true, in: f) == [.agy])
        #expect(Permissions.remembered(f) == [.agy])
        try? FileManager.default.removeItem(at: f)
    }

    @Test func piHasNoPromptsSoItsPaneIsUnrestrictedEitherWay() {
        #expect(words(.pi, unrestricted: true) == words(.pi, unrestricted: false))
        #expect(!Permissions.canAsk(.pi) && Permissions.unrestricted(.pi, ticked: false))
        #expect(Permissions.canAsk(.claude) && Permissions.canAsk(.codex))
        #expect(!Permissions.unrestricted(.claude, ticked: false) && Permissions.unrestricted(.claude, ticked: true))
        #expect(!Permissions.unrestricted(.runner, ticked: true) && !Permissions.unrestricted(.shell, ticked: true))
    }

    @Test func theTickIsRememberedPerHarnessAndNoneOnAFreshInstall() {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("unrestricted-\(UUID().uuidString)")
        #expect(Permissions.remembered(f).isEmpty)
        #expect(Permissions.remember(.claude, ticked: true, in: f) == [.claude])
        #expect(Permissions.remember(.pi, ticked: true, in: f) == [.claude], "pi has nothing to remember")
        #expect(Permissions.remember(.codex, ticked: true, in: f) == [.claude, .codex])
        #expect(Permissions.remember(.claude, ticked: false, in: f) == [.codex])
        #expect(Permissions.remembered(f) == [.codex])
        try? FileManager.default.removeItem(at: f)
    }
}
