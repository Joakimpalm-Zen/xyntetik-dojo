import Foundation
import Testing
@testable import XHSCore

@Suite struct RemoteRunnerTests {
    @Test func runnerControlCannotLaunchOverSSH() {
        for host in [nil, "", "user@box"] as [String?] {
            for shell in [RemoteShell.posix, .windows] {
                let plan = Launcher.plan(kind: .runner, paneName: "runner-1", host: host, port: 7788,
                                         token: "tok", runnerModel: nil, loginShell: "/bin/zsh", remoteShell: shell)
                #expect(plan == Launcher.runnerRoleError(LocalRunner.refusal))
            }
        }
    }

    @Test func aPiPaneOnThisMacIsToldWhichRunnerToUse() {
        func env(_ url: String?) -> [String: String] {
            Launcher.plan(kind: .pi, paneName: "pi-1", host: nil, port: 7788, token: "tok", runnerModel: nil,
                          loginShell: "/bin/zsh", runnerURL: url).environment
        }
        #expect(env("http://127.0.0.1:18081/v1")["DOJO_RUNNER_URL"] == "http://127.0.0.1:18081/v1")
        // without a choice it uses this Mac's Runner, as before: no variable at all
        #expect(env(nil)["DOJO_RUNNER_URL"] == nil)
    }

    @Test func remoteAgentsKeepTheBusTunnelWithoutOpeningAModelTunnel() {
        for kind in [HarnessKind.pi, .deshi] {
            let plan = Launcher.plan(kind: kind, paneName: "worker", host: "user@box", port: 7788,
                                     token: "tok", runnerModel: nil, loginShell: "/bin/zsh", remotePort: 50001)
            let command = plan.args.joined(separator: " ")
            #expect(command.contains("-R 50001:127.0.0.1:7788"))
            let ssh = shellArgs(plan.args[3])
            #expect(!ssh.contains("-L") && !command.contains("dojo-runner"))
            #expect(plan.environment["DOJO_RUNNER_URL"] == nil)
        }
    }

    @Test func aWindowsHostNamesItsMSYS2BashInTheSshSession() {
        // cmd.exe expanded the variable: that path is used
        let named = "Windows_NT C:\\localai\\Origin\\msys64\\usr\\bin\\bash.exe\r\n"
        #expect(RemoteShell.detect(probeOutput: named) == .windows)
        #expect(RemoteShell.msysBash(probeOutput: named) == #"C:\localai\Origin\msys64\usr\bin\bash.exe"#)
        // unset: cmd.exe leaves it as written, and the standard location is used
        #expect(RemoteShell.msysBash(probeOutput: "Windows_NT %DOJO_MSYS2_BASH%\r\n") == nil)
        #expect(RemoteShell.msysBash(probeOutput: "Windows_NT \r\n") == nil)
        // a POSIX host answers with the words as written
        #expect(RemoteShell.msysBash(probeOutput: "%OS% %DOJO_MSYS2_BASH%\n") == nil)
        // a path with a character cmd.exe would act on is not used
        #expect(RemoteShell.msysBash(probeOutput: "Windows_NT C:\\a&b\\bash.exe") == nil)
        #expect(RemoteShell.msysBash(probeOutput: #"Windows_NT C:\a"b\bash.exe"#) == nil)
        // the pane's command runs that bash; one with a space is quoted for cmd.exe
        let plain = Launcher.plan(kind: .claude, paneName: "claude-1", host: "box", port: 7788, token: "t",
                                  runnerModel: nil, loginShell: "/bin/zsh", remoteShell: .windows,
                                  msysBash: #"D:\tools\msys2\usr\bin\bash.exe"#).args[3]
        #expect((shellArgs(plain).last ?? "").contains(#"inherit&& D:\tools\msys2\usr\bin\bash.exe -lc "#))
        let spaced = Launcher.windowsRemoteCommand(inner: "true", bash: #"C:\local ai\bash.exe"#)
        #expect(spaced.hasPrefix(#"set MSYS2_PATH_TYPE=inherit&& "C:\local ai\bash.exe" -lc "#))
        #expect(Launcher.windowsRemoteCommand(inner: "true").hasPrefix(#"set MSYS2_PATH_TYPE=inherit&& C:\msys64\usr\bin\bash.exe -lc "#))
    }
}
