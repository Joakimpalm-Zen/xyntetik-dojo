#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Foundation
import Testing
@testable import BockaCore

/// A plan on another machine: its address, and what reaches ssh's command line.
@Suite struct RemotePlanTests {
    @Test(arguments: [false, true])
    func aHostThatClosesInputWhileReceivingAChangeIsReported(persistent: Bool) throws {
        let plan = try RemotePlan("ssh://tester@host.example.org/plan")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let environment = ["BOCKA_SSH": "false", "BOCKA_CACHE_DIR": cache.path]
        // More than the pipe can buffer, even if the child has yet to exit.
        let request = RemoteCall.Request(plan: plan.path, argv: ["set", "T1", "body=" + String(repeating: "x", count: 2_000_000)], actor: nil)
        do {
            if persistent {
                let connection = HostConnection(plan: plan, environment: environment)
                _ = try connection.send(request)
            } else {
                _ = try RemoteCall.send(request, to: plan, environment: environment)
            }
            Issue.record("A closed connection returned an answer")
        } catch {
            #expect(String(describing: error).contains("cannot reach the plan's host host.example.org"))
        }
    }

    @Test func theAddressIsReadAndWrittenBackTheSame() throws {
        let plan = try RemotePlan("ssh://tester@host.example.org:2222/srv/plans/one?bocka=/opt/bocka/bin/bocka")
        #expect(plan.user == "tester" && plan.host == "host.example.org" && plan.port == 2222)
        #expect(plan.path == "/srv/plans/one")
        #expect(plan.command == "/opt/bocka/bin/bocka")
        #expect(plan.destination == "tester@host.example.org")
        #expect(try RemotePlan(plan.text) == plan)
        let short = try RemotePlan("ssh://box/home/me/Plan folder")
        #expect(short.user == nil && short.port == nil && short.command == nil)
        #expect(short.path == "/home/me/Plan folder")
        #expect(short.destination == "box")
    }

    @Test func aFolderIsNotAPlanOnAnotherMachine() {
        #expect(!RemotePlan.isRemote("/home/me/plan"))
        #expect(!RemotePlan.isRemote("plan"))
        #expect(RemotePlan.isRemote("ssh://box/plan"))
    }

    /// The user, the host and the command are the parts a command line gets. None may read as an option
    /// of ssh or as more than one word to the host's shell.
    @Test func whatCouldReachACommandLineAsMoreThanANameIsRefused() {
        for bad in ["ssh://-oProxyCommand=x/plan", "ssh://-l@host/plan", "ssh://us er@host/plan", "ssh://host;id/plan",
                    "ssh://host", "ssh://host/", "ssh://user" + ":pass" + "@host/plan", "ssh://host/plan#x",
                    "ssh://host/plan?bocka=bocka", "ssh://host/plan?bocka=/bin/sh%20-c%20id", "ssh://host/plan?bocka=/bin/b;id",
                    "ssh://host/plan?other=1", "ssh://host/plan?bocka=/a/$(id)", "http://host/plan"] {
            #expect(throws: StoreError.self, "\(bad)") { _ = try RemotePlan(bad) }
        }
    }

    @Test func theHostsCommandLineIsFixedAndCarriesNothingOfTheRequest() throws {
        let plan = try RemotePlan("ssh://tester@host.example.org/srv/a plan; rm -rf x")
        let arguments = RemoteCall.sshArguments(plan, sockets: URL(fileURLWithPath: "/cache/ssh"))
        #expect(arguments.last == "command -v bocka >/dev/null 2>&1 && exec bocka remote; exec \"$HOME/.local/bin/bocka\" remote")
        #expect(arguments.suffix(3).first == "--")
        #expect(arguments.suffix(2).first == "tester@host.example.org")
        #expect(!arguments.contains { $0.contains("a plan") })
        #expect(arguments.contains("BatchMode=yes") && arguments.contains("ConnectTimeout=10"))
        // One login for a run of commands: OpenSSH's own connection sharing, on a socket named by the destination
        let socket = try #require(RemoteCall.socketPath(for: plan, in: URL(fileURLWithPath: "/cache/ssh")))
        #expect(arguments.contains("ControlMaster=auto") && arguments.contains("ControlPersist=60") && arguments.contains("ControlPath=\(socket)"))
        #expect(socket.hasPrefix("/cache/ssh/") && socket.count == "/cache/ssh/".count + 16)
        let named = try RemotePlan("ssh://host.example.org:2200/srv/plan?bocka=/opt/b/bocka")
        #expect(RemoteCall.hostCommand(named) == "exec /opt/b/bocka remote")
        #expect(RemoteCall.sshArguments(named, sockets: nil) == ["-o", "BatchMode=yes", "-o", "ConnectTimeout=10", "-p", "2200", "--", "host.example.org", "exec /opt/b/bocka remote"])
    }

    /// ssh makes the socket under a temporary name, the path with a dot and sixteen characters more, and
    /// the system refuses a socket path over its limit (seen on a Mac: a folder of 49 bytes, ssh's own
    /// forty character name and that suffix came to 107 of 103, and every command failed).
    @Test func theSocketsPathFitsTheSystemsLimitWithWhatSshAddsToIt() throws {
        let plan = try RemotePlan("ssh://tester@host.example.org:2222/srv/plan")
        let limit = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
        #expect(RemoteCall.socketPathLimit == limit)
        // the deepest folder the rule lets through: its socket, as ssh first names it, is exactly at the limit
        let deepest = limit - RemoteCall.sshTemporarySuffix - RemoteCall.socketNameLength - 1
        let folder = URL(fileURLWithPath: "/" + String(repeating: "d", count: deepest - 1))
        let socket = try #require(RemoteCall.socketPath(for: plan, in: folder))
        #expect((socket + "." + String(repeating: "X", count: 16)).utf8.count == limit)
        // one byte deeper: no socket, and the command still has its login, without sharing
        let tooDeep = URL(fileURLWithPath: folder.path + "e")
        #expect(RemoteCall.socketPath(for: plan, in: tooDeep) == nil)
        let alone = RemoteCall.sshArguments(plan, sockets: tooDeep)
        #expect(!alone.contains { $0.hasPrefix("Control") })
        #expect(alone.suffix(2).first == "tester@host.example.org" && alone.contains("BatchMode=yes"))
        // one host, one socket; another port or user is another login
        #expect(RemoteCall.socketPath(for: plan, in: folder) == socket)
        #expect(RemoteCall.socketPath(for: try RemotePlan("ssh://tester@host.example.org/srv/other"), in: folder) != socket)
        // a percent sign in the folder is not one of ssh's tokens
        #expect(RemoteCall.sshArguments(plan, sockets: URL(fileURLWithPath: "/c%h")).contains { $0.hasPrefix("ControlPath=/c%%h/") })
    }

    @Test func aRequestIsOneLineOfJSONWithThePlanAndTheWordsAsData() throws {
        let request = RemoteCall.Request(plan: "/srv/a plan", argv: ["set", "T1", "body+=two\nlines; $(id)"], actor: "laptop")
        let line = try JSONEncoder().encode(request)
        #expect(!line.contains(0x0A))
        #expect(try JSONDecoder().decode(RemoteCall.Request.self, from: line) == request)
        #expect(request.protocol == RemoteCall.protocolNumber && request.do == "run")
    }

    @Test func theConfigKeepsOneChoiceAFolderOrAPlanOnAnotherMachine() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-config-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let config = BockaConfig(dir: dir)
        #expect(config.store == nil && config.remote == nil)
        let plan = try RemotePlan("ssh://tester@host.example.org/srv/plan")
        try config.setRemote(plan)
        #expect(config.remote == plan)
        #expect(config.store == nil)
        #expect(StoreLocation.resolve(flag: nil, environment: [:], config: config) == nil)
        try config.setStore(URL(fileURLWithPath: "/tmp/a-folder"))
        #expect(config.remote == nil)
        #expect(config.store?.path == "/tmp/a-folder")
    }
}
