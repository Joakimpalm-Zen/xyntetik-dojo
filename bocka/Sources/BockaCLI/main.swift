import BockaCore
import Foundation

let usage = """
usage:
  bocka --version
  bocka init <dir> [--name "..."]
  bocka use <dir>
  bocka use ssh://user@host/path/to/plan    a plan on another machine: every command then runs there, over ssh
  bocka copy                                fills this machine's read-only copy of such a plan, each file checked; reads use it while the host is away
  bocka where
  bocka rename "<name>"
  bocka import <plan.md> --out <dir> [--archive <dir>] [--writable] [--name "..."]
  bocka check [<dir>] [--source <plan.md>]
  bocka show <ID> [--json]
  bocka list [--project R]
  bocka set <ID> owner_decision="..." owner_options="Recommended :: why | Other"
  bocka search <text> [--project R] [--limit <n>]
  bocka ready [--unreviewed] [--project R] [--runs-on <name>] [--limit <n>] [--claim [--ttl 4h]]
  bocka prio [<ID> [--first | --before <ID> | --after <ID> | --off]]   the owner's priority queue: alone, the whole queue in order with each item's state; with an ID, puts it at the end or where asked, or takes it out
  bocka waiting [--project R]
  bocka active [--project R]
  bocka prime [--as <name>] [--limit <n>]   a session's brief: what changed since you looked, your claims, the next ready items, the rules
  bocka changes [--as <name>] [--since <2h | time>] [--all] [--limit <n>]   what others changed since you last looked
  bocka coordinator [<pane> | --clear]      the Dojo pane told of the owner's changes when no claim holder can be
  bocka due [--project R]                   holds whose wake date came and verifications that expired
  bocka claim <ID> [--ttl 4h]               the holder claiming again renews; 4h unless --ttl says otherwise
  bocka release <ID>
  bocka export [--project R] [--runs-on <name>] [--bodies] [--closed-days <n>] [--into <file>]
  bocka notes
  bocka note <n | text>
  bocka note set <n | text> [title=...] [body=...] [body+=...] [replace_body=...]   as for an item; the file name stays
  bocka note retire <n>                     moves the note to notes/retired/, out of every view
  bocka log [<ID>] [--since <date>] [--limit <n>]
  bocka set <ID> status=<status> [note="..."] [evidence=pr:<n>,commit:<sha>,...]   a done needs evidence
  bocka set <ID> [title=...] [size=...] [body=...] [runs_on=a,b] [repos=a,b] [reviewed=true] [markers=a,b]
  bocka set <ID> body+="..."                adds a paragraph to the body
  bocka set <ID> body="..."                 replaces the body, refused if it keeps under half the old words
  bocka set <ID> replace_body="..."         replaces the body whatever it held
  bocka set <ID> hold="reason"              hold= releases it; the same for owner_decision= and owner_action=
  bocka set <ID> hold="why" hold_until=2026-12-15   a hold that comes back on a date (bocka due)
  bocka set <ID> verified=today [verify_every=30d]   the premise was checked; it expires after the interval
  bocka set <ID> owner_problem=             clears the owner's report of a problem, once it is dealt with
  bocka new --parent <ID> --title "..." [--size M]
  bocka revive <ID> --parent <ID> --title "..." [--body "..."] [--size M]   an archived item back under its own ID
  bocka project new <LETTERS> "<title>"
  bocka move <ID> --parent <ID> [--before <ID> | --after <ID>]
  bocka attach <ID> <picture> --caption "..."   copies a PNG, JPEG, GIF, HEIC or WebP (at most 10 MB) beside the item
  bocka detach <ID> <file>                  takes a picture out of the text and moves it to the item's removed folder
  bocka link <ID> blocked_by|same_as|related <ID>
  bocka unlink <ID> blocked_by|same_as|related <ID>

Read commands list, show, ready, waiting, active, log, search, prime, due, changes and prio take --json.
Commands that work on a store take --dir <dir>. Without it: BOCKA_STORE, then the folder from
bocka use. Commands that change a store take --as <name> for the change log. Without it:
BOCKA_ACTOR, then the Dojo pane name, then "cli".

"""
var jsonOutput = false
let environment = ProcessInfo.processInfo.environment
let config = BockaConfig.standard()
/// Started as bocka-relay, the link `make install-cli` leaves beside bocka for ~/.dojo/relay to name.
let isRelay = URL(fileURLWithPath: CommandLine.arguments[0]).lastPathComponent == "bocka-relay"

func fail(_ message: String, code: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

/// Splits arguments into positionals and `--key value` options, refusing any key not listed.
func parse(_ arguments: [String], options: Set<String>) -> (positional: [String], options: [String: String]) {
    var positional: [String] = []
    var found: [String: String] = [:]
    var i = 0
    while i < arguments.count {
        let word = arguments[i]
        if word.hasPrefix("--") {
            let key = String(word.dropFirst(2))
            guard options.contains(key), i + 1 < arguments.count else { fail(usage, code: 2) }
            found[key] = arguments[i + 1]
            i += 2
        } else {
            positional.append(word)
            i += 1
        }
    }
    return (positional, found)
}

func readBytes(_ path: String) -> [UInt8] {
    guard let data = FileManager.default.contents(atPath: path) else { fail("cannot read \(path)") }
    return [UInt8](data)
}

func location(_ options: [String: String]) -> StoreLocation {
    guard let found = StoreLocation.resolve(flag: options["dir"] ?? options["store"], environment: environment, config: config) else {
        fail("no plan folder is configured. Run bocka use <dir>, or bocka init <dir> to make one, or pass --dir or set BOCKA_STORE.")
    }
    return found
}

/// Reads a plan, taking again from this machine's private index what did not change since the last read.
func keptLoad(_ url: URL) throws -> Store {
    try ReadKeeper.commandLine(for: url, environment: environment).load(url)
}

func loadStore(_ url: URL, warn: Bool = true) -> Store {
    do {
        let store = try keptLoad(url)
        if warn, let reason = store.readOnlyReason { FileHandle.standardError.write(Data("warning: \(reason)\n".utf8)) }
        return store
    } catch {
        fail("cannot load the store at \(url.path): \(error)")
    }
}

/// The project a command was asked to keep to, or nil for all. A letter that names no project is
/// refused: an empty answer would read as "nothing there" when the question was mistyped.
func projectFilter(_ options: [String: String], in store: Store) -> String? {
    guard let id = options["project"] else { return nil }
    guard store.projects.contains(where: { $0.id == id }) else {
        fail("refused: no project \(id). The projects: \(store.projects.map(\.id).joined(separator: ", "))")
    }
    return id
}

/// A plan on another machine, from its ssh:// form, or the reason it is refused.
func remotePlan(_ text: String) -> RemotePlan {
    do {
        return try RemotePlan(text)
    } catch {
        fail("\(error)", code: 2)
    }
}

/// The plan a command is for, when it is on another machine: `--dir` or `--store`, then BOCKA_STORE,
/// then the config file, the first of them that is set. A folder in an earlier one wins over an
/// ssh:// place in a later one, so `--dir <folder>` works on a local plan beside a remote one, and
/// `--dir ssh://...` on a second plan on a host.
func chosenRemote(flag: String?) -> (RemotePlan, StoreLocation.Source)? {
    if let flag { return RemotePlan.isRemote(flag) ? (remotePlan(flag), .flag) : nil }
    if let path = environment["BOCKA_STORE"], !path.isEmpty {
        return RemotePlan.isRemote(path) ? (remotePlan(path), .environment) : nil
    }
    return config.remote.map { ($0, .config) }
}

/// One command run on the plan's host. Throws when the host cannot be reached.
func reach(_ plan: RemotePlan, _ argv: [String]) throws -> RemoteCall.Answer {
    // The name for the change log, when this side has one: BOCKA_ACTOR, or the Dojo pane this runs in.
    let named = environment["BOCKA_ACTOR"]?.isEmpty == false || environment["DOJO_PANE"]?.isEmpty == false
    let answer = try RemoteCall.send(RemoteCall.Request(plan: plan.path, argv: argv, actor: named ? actor(nil) : nil), to: plan, environment: environment)
    if let refused = answer.refused { fail("refused by \(plan.host): \(refused)", code: 2) }
    // The host's answer is the host's answer whoever asked: when it shows the plan there in the state
    // this machine's copy is of, the copy is noted as checked now. A host from before this sends no
    // state, and nothing is noted.
    if let token = answer.token { PlanCopy(dir: PlanCopy.folder(for: plan)).noteChecked(Mutator.utcTimestamp(), token: token) }
    return answer
}

/// The same, where unreachable ends this command with the reason and ssh's own code.
func ask(_ plan: RemotePlan, _ argv: [String]) -> RemoteCall.Answer {
    do {
        return try reach(plan, argv)
    } catch {
        fail("\(error)", code: 255)
    }
}

/// What reads the plan and writes nothing, on any machine: with the host away these answer from this
/// machine's copy, when it has one, and say so. `prime` and `changes` move an agent's place and
/// `ready --claim` claims, so they are not among them.
let readsFromACopy: Set<String> = ["list", "show", "ready", "waiting", "active", "log", "search", "due", "notes", "export"]

/// With the host away, a read from this machine's copy: the same command, as a process of its own on
/// the copy's folder. Returns when there is no copy or the command is no plain read.
func answerFromTheCopy(_ plan: RemotePlan, _ command: String, _ rest: [String], because reason: Error) {
    let copy = PlanCopy(dir: PlanCopy.folder(for: plan))
    guard readsFromACopy.contains(command), !(command == "ready" && rest.contains("--claim")), let state = copy.state else { return }
    // "filled" is when something was last fetched; a window that has asked since knows a later time
    let checked = state.checked.map { ", last checked with the host \($0)" } ?? ""
    FileHandle.standardError.write(Data("\(reason). Answered from this machine's copy, filled \(state.filled)\(checked).\n".utf8))
    let process = Process()
    process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = [command] + rest
    var child = environment
    child["BOCKA_STORE"] = copy.dir.path
    process.environment = child
    do { try process.run() } catch { return }
    process.waitUntilExit()
    exit(process.terminationStatus)
}

/// `bocka copy`: brings this machine's copy of a plan on another machine up to the host's files and
/// says where it is. One login for the whole fill.
func runCopy(_ arguments: [String]) {
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    guard let (plan, _) = chosenRemote(flag: args.options["dir"] ?? args.options["store"]) else {
        fail("refused: this plan is a folder on this machine. A copy is of a plan on another one: bocka use ssh://user@host/path/to/plan")
    }
    let copy = PlanCopy(dir: PlanCopy.folder(for: plan))
    let host = HostConnection(plan: plan, environment: environment)
    defer { host.close() }
    // A write on the host between the manifest and a file's fetch makes that file not check: asked again.
    var failure: Error = StoreError("not filled")
    for _ in 0..<3 {
        do {
            let fill = try copy.fill(from: host, address: plan.text, now: Mutator.utcTimestamp())
            print(copy.dir.path)
            print("a copy of \(plan.text): \(fill.summary), read-only")
            return
        } catch {
            failure = error
            if "\(error)".hasPrefix("cannot reach") { break }
        }
    }
    fail("\(failure)", code: "\(failure)".hasPrefix("cannot reach") ? 255 : 1)
}

/// Commands that work on this machine's own files or config whatever plan is chosen.
let localCommands: Set<String> = ["help", "--help", "-h", "--version", "init", "use", "where", "import", "remote", "copy"]

/// Commands that take the plan itself as an argument, with the options of theirs that take a value:
/// `bocka check [<dir>] [--source <plan.md>]`. The others take the plan from --dir, BOCKA_STORE or the
/// choice made with `bocka use`, and their arguments are items, notes and words.
let commandsThatNameThePlan: [String: Set<String>] = ["check": ["--source"]]

/// Where a command's plan argument is among its words, or nil when it has none or was given none.
func folderArgument(of command: String, in words: [String]) -> Int? {
    guard let valued = commandsThatNameThePlan[command] else { return nil }
    var at = 0
    while at < words.count {
        if valued.contains(words[at]) {
            at += 2
        } else if words[at].hasPrefix("--") {
            at += 1
        } else {
            return at
        }
    }
    return nil
}

/// Runs the command on the plan's host when the plan is there, and ends with its output and exit code.
/// Returns when the plan is a folder on this machine.
func forwardIfRemote(_ command: String, _ arguments: [String]) {
    guard !localCommands.contains(command) else { return }
    var rest = arguments, flag: String?
    while let at = rest.firstIndex(where: { $0 == "--dir" || $0 == "--store" }), at + 1 < rest.count {
        flag = rest[at + 1]
        rest.removeSubrange(at...(at + 1))
    }
    // A plan named as the command's own argument names it as --dir does: a folder is a plan on this
    // machine and is never sent to another one, where the same path would be another folder or none.
    if flag == nil, let at = folderArgument(of: command, in: rest) {
        flag = rest[at]
        rest.remove(at: at)
    }
    guard let (plan, _) = chosenRemote(flag: flag) else { return }
    // What names a file of this machine cannot run on another one.
    let localFile: String? = command == "attach" ? "attach reads a picture from this machine"
        : command == "export" && rest.contains("--into") ? "export --into writes a file on this machine"
        : command == "check" && rest.contains("--source") ? "check --source reads a file of this machine" : nil
    if let localFile {
        fail("refused: \(localFile), and this plan is on \(plan.host). Run it there.")
    }
    let answer: RemoteCall.Answer
    do {
        answer = try reach(plan, [command] + rest)
    } catch {
        answerFromTheCopy(plan, command, rest, because: error)
        fail("\(error)", code: 255)
    }
    FileHandle.standardOutput.write(Data(answer.out.utf8))
    FileHandle.standardError.write(Data(answer.err.utf8))
    exit(answer.exit ?? 1)
}

/// `bocka remote`, on the plan's host: a request a line on standard input, an answer a line on standard
/// output, until the input ends. A command is run as a process of its own, this same program, on the
/// plan the request names, so what a command prints and how it ends come back as they are.
func runRemote() {
    func answer(_ value: RemoteCall.Answer) {
        var line = (try? JSONEncoder().encode(value)) ?? Data("{}".utf8)
        line.append(0x0A)
        FileHandle.standardOutput.write(line)
    }
    var snapshots: [String: PlanSnapshot] = [:]
    while let line = readLine(strippingNewline: true) {
        guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        guard let request = try? JSONDecoder().decode(RemoteCall.Request.self, from: Data(line.utf8)) else {
            answer(RemoteCall.Answer(exit: nil, refused: "not a request this bocka reads (it speaks protocol \(RemoteCall.protocolNumber))"))
            continue
        }
        guard request.protocol == RemoteCall.protocolNumber else {
            answer(RemoteCall.Answer(exit: nil, refused: "the request is protocol \(request.protocol), this bocka speaks \(RemoteCall.protocolNumber): bring both machines to the same version"))
            continue
        }
        // What a copy of the plan asks: answered here, by this process, which remembers what it hashed.
        if ["token", "manifest", "read"].contains(request.do) {
            let snapshot = snapshots[request.plan] ?? PlanSnapshot(dir: URL(fileURLWithPath: request.plan))
            snapshots[request.plan] = snapshot
            do {
                var reply = RemoteCall.Answer(exit: 0)
                switch request.do {
                case "token": reply.token = try snapshot.token()
                case "manifest":
                    let manifest = try snapshot.manifest()
                    (reply.token, reply.files) = (manifest.token, manifest.files)
                default:
                    let part = try snapshot.bytes(path: request.path ?? "", from: request.from ?? 0, count: request.count ?? PlanCopy.chunk)
                    (reply.data, reply.size) = (part.data.base64EncodedString(), part.size)
                }
                answer(reply)
            } catch {
                answer(RemoteCall.Answer(exit: nil, refused: "\(error)"))
            }
            continue
        }
        // One operation from a window on a copy: done here by the mutation layer, as the owner's, and the
        // panes that hold the items hear of it from this machine, as they do from a window here.
        if request.do == "apply" {
            guard let operation = request.request else {
                answer(RemoteCall.Answer(exit: nil, refused: "nothing to apply"))
                continue
            }
            var reply = RemoteCall.Answer(exit: 0)
            do {
                let plan = URL(fileURLWithPath: request.plan)
                var mutator = try Mutator(dir: plan, actor: request.actor.flatMap { $0.isEmpty ? nil : $0 } ?? Actor.app,
                                          keeper: ReadKeeper.commandLine(for: plan, environment: environment))
                defer { tellPanes(mutator.takeWritten(), plan: plan) }
                reply.change = try mutator.apply(operation, based: request.based ?? [:])
            } catch let error as MutationError {
                reply.exit = 1
                reply.denied = "\(error)"
            } catch {
                reply.exit = 1
                reply.denied = "\(error)"
            }
            answer(reply)
            continue
        }
        guard request.do == "run", let command = request.argv.first else {
            answer(RemoteCall.Answer(exit: nil, refused: "this bocka does not know the request \(request.do)"))
            continue
        }
        // Not through here: another hop, and this machine's own choice of plan.
        guard command != "remote", command != "use" else {
            answer(RemoteCall.Answer(exit: nil, refused: "\(command) is not run for another machine"))
            continue
        }
        let process = Process(), out = Pipe(), err = Pipe()
        process.executableURL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = request.argv
        var childEnvironment = environment.filter { !["BOCKA_STORE", "BOCKA_ACTOR", "DOJO_PANE", "DOJO_TOKEN"].contains($0.key) }
        childEnvironment["BOCKA_STORE"] = request.plan
        if let actor = request.actor, !actor.isEmpty { childEnvironment["BOCKA_ACTOR"] = actor }
        process.environment = childEnvironment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err
        do {
            try process.run()
        } catch {
            answer(RemoteCall.Answer(exit: nil, refused: "cannot start bocka here: \(error.localizedDescription)"))
            continue
        }
        var said = Data()
        let done = DispatchSemaphore(value: 0)
        let errors = err.fileHandleForReading
        Thread.detachNewThread {
            saidBox.data = errors.readDataToEndOfFile()
            done.signal()
        }
        let printed = out.fileHandleForReading.readDataToEndOfFile()
        done.wait()
        said = saidBox.data
        process.waitUntilExit()
        var reply = RemoteCall.Answer(exit: process.terminationStatus, out: String(decoding: printed, as: UTF8.self),
                                      err: String(decoding: said, as: UTF8.self))
        // The plan's state as the command left it: the machine that asked can tell from it whether its
        // own copy is as this host has the plan. A look at each file's length and time, no file opened.
        reply.token = try? (snapshots[request.plan] ?? PlanSnapshot(dir: URL(fileURLWithPath: request.plan))).token()
        answer(reply)
    }
}

/// The owner's changes go, one line each, to the pane that holds the item, else the coordinator: what a
/// window does on its own machine (`Push`), done here for a window on another one. Without Dojo on
/// this machine nothing is sent.
func tellPanes(_ written: [LogEntry], plan: URL) {
    let owner = written.filter { $0.actor == Actor.app }
    guard !owner.isEmpty, let machine = config.machine, let store = try? keptLoad(plan) else { return }
    let messages = Push.messages(owner, plan: plan, store: store, machine: machine, coordinator: config.coordinator(at: plan))
    guard !messages.isEmpty else { return }
    let dojo = DojoSend.standard(environment: environment)
    dojo.send(messages)
    dojo.drain()
}

/// What a command on the host wrote to its standard error, read on a thread of its own.
final class SaidBox: @unchecked Sendable { var data = Data() }
let saidBox = SaidBox()

func runInit(_ arguments: [String]) {
    let args = parse(arguments, options: ["name"])
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    let url = URL(fileURLWithPath: args.positional[0])
    var isDirectory: ObjCBool = false
    if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue {
        fail("refused: \(url.path) is a file, not a folder")
    }
    do {
        try StoreFolder.create(at: url, name: args.options["name"])
    } catch {
        fail("refused: \(error)")
    }
    print("made a plan folder at \(url.path)")
    print("next: bocka use \(args.positional[0])")
}

func runUse(_ arguments: [String]) {
    let args = parse(arguments, options: [])
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    if RemotePlan.isRemote(args.positional[0]) {
        let plan = remotePlan(args.positional[0])
        // The host is asked before the choice is kept: a plan that cannot be reached is not chosen.
        let answer = ask(plan, ["where"])
        guard answer.exit == 0 else { fail("refused: \(plan.host) has no plan folder at \(plan.path): \(answer.err.trimmingCharacters(in: .whitespacesAndNewlines))") }
        do {
            try config.setRemote(plan)
        } catch {
            fail("cannot write the config: \(error)")
        }
        let name = answer.out.split(separator: "\n").first { $0.hasPrefix("name: ") }.map { String($0.dropFirst(6)) } ?? plan.path
        print("using \(name) on \(plan.host) at \(plan.path)")
        print("every command runs there; this machine opens no file of the plan")
        return
    }
    let url = URL(fileURLWithPath: args.positional[0]).standardizedFileURL
    guard StoreFolder.isStore(url) else { fail("refused: \(url.path) is not a plan folder") }
    let store = loadStore(url)
    do {
        try config.setStore(url)
    } catch {
        fail("cannot write the config: \(error)")
    }
    print("using \(store.name) at \(url.path)")
}

func runRename(_ arguments: [String]) {
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    let url = location(args.options).url
    do {
        try StoreFolder.setName(url, to: args.positional[0])
    } catch {
        fail("refused: \(error)")
    }
    print("this plan is now called \(loadStore(url, warn: false).name)")
}

func runWhere(_ arguments: [String]) {
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    if let (plan, source) = chosenRemote(flag: args.options["dir"] ?? args.options["store"]) {
        print(plan.text)
        print("from: \(source.rawValue)")
        do {
            let answer = try reach(plan, ["where"])
            let name = answer.out.split(separator: "\n").first { $0.hasPrefix("name: ") }
            print(name.map(String.init) ?? "name: not read: \(answer.err.trimmingCharacters(in: .whitespacesAndNewlines))")
        } catch {
            print("name: not read: \(error)")
        }
        print("on another machine: every command runs on \(plan.host)")
        let copy = PlanCopy(dir: PlanCopy.folder(for: plan))
        print(copy.state.map { "copy: \(copy.dir.path), filled \($0.filled)" + ($0.checked.map { ", last checked with the host \($0)" } ?? "") }
              ?? "copy: none on this machine (bocka copy makes one)")
        return
    }
    let found = location(args.options)
    print(found.url.path)
    print("from: \(found.source.rawValue)")
    print("name: \(loadStore(found.url).name)")
}

func runImport(_ arguments: [String]) {
    let writable = arguments.contains("--writable")
    let args = parse(arguments.filter { $0 != "--writable" }, options: ["out", "archive", "name"])
    guard args.positional.count == 1, let out = args.options["out"] else { fail(usage, code: 2) }
    do {
        let outcome = try ImportOutcome.run(plan: URL(fileURLWithPath: args.positional[0]),
                                            archive: args.options["archive"].map { URL(fileURLWithPath: $0) },
                                            out: URL(fileURLWithPath: out), readOnly: !writable, requireEmpty: writable,
                                            name: args.options["name"])
        for line in outcome.summary { print(line) }
        if !outcome.accounting.passed {
            for problem in outcome.accounting.problems { print("  \(problem)") }
            exit(1)
        }
    } catch {
        fail("import failed: \(error)")
    }
}

func runCheck(_ arguments: [String]) {
    let args = parse(arguments, options: ["source", "dir", "store"])
    guard args.positional.count <= 1 else { fail(usage, code: 2) }
    let folder = args.positional.first.map { URL(fileURLWithPath: $0) } ?? location(args.options).url
    var store = loadStore(folder, warn: false)
    // What an interrupted write left more than a day ago goes, and is said to have gone: a warning that
    // stands in every check is read by nobody.
    for gone in store.removeOldTemp(in: folder) {
        print("removed: \(gone.path), a temp file an interrupted write left \(Store.ageWords(gone.age)) ago")
    }
    let result = store.check()
    for error in result.errors { print("error: \(error)") }
    for warning in result.warnings { print("warning: \(warning)") }
    print("\(store.items.count) items, \(store.notes.count) notes: \(result.errors.count) errors, \(result.warnings.count) warnings, \(result.conflicts.count) conflicts to resolve")
    print("mentions with no item: \(result.archivedMentionCount) archived (\(result.archived.count) IDs), \(result.unresolvedMentionCount) unknown (\(result.unresolved.count) IDs)")
    var ok = result.errors.isEmpty
    if let source = args.options["source"] {
        let accounting = Accounting.verify(store, source: readBytes(source))
        print("byte accounting: \(accounting.passed ? "PASS" : "FAIL"), \(accounting.bytes) of \(accounting.sourceBytes) bytes in \(accounting.spans) spans")
        for problem in accounting.problems { print("  \(problem)") }
        ok = ok && accounting.passed
    }
    if !ok { exit(1) }
}

func runShow(_ arguments: [String]) {
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    let store = loadStore(location(args.options).url)
    let id = args.positional[0]
    guard let item = store.item(id), let bytes = try? item.rendered() else {
        if let files = store.retired.files[id] {
            if jsonOutput { emitJSON("show", ["retired": ["id": id, "files": files]]); return }
            print("\(id) is retired: not in this store. The archive names it in \(files.joined(separator: ", ")).")
            return
        }
        fail("no item \(id)")
    }
    if jsonOutput { emitJSON("show", ["item": itemJSON(item, in: store)]); return }
    print(String(decoding: bytes, as: UTF8.self), terminator: "")
    if item.body.utf8.last != 0x0A, !item.body.isEmpty { print() }
    let blocks = store.blocks(id)
    if !blocks.isEmpty { print("(blocks: \(blocks.joined(separator: ", ")))") }
    print(readinessLine(store, item))
    if let said = item.discussion { print("(the owner wants to discuss, \(said.date)\(said.comment.map { ": \($0)" } ?? ""))") }
    if let said = item.problem { print("(the owner reported a problem, \(said.date): \(said.comment))") }
    if item.lacksOptions { print("(no options yet)") }
    let waiting = store.unblocks(id)
    if !waiting.isEmpty { print("(unblocks \(waiting.count) open: \(waiting.prefix(8).map(\.id).sorted().joined(separator: ", "))\(waiting.count > 8 ? " and more" : ""))") }
    if let holder = item.definedIn {
        print("(the text is in \(holder), lines \(item.sourceLines?.description ?? "?"))")
    }
    let partners = store.conflicts(of: id)
    if !partners.isEmpty { print("(conflict to resolve with \(partners.joined(separator: ", ")))") }
    // Where each picture is, and whether it can be opened now; a stat, never a read
    let dir = location(args.options).url
    for line in item.pictures {
        guard let path = store.picturePath(line) else { print("(picture \(line.path): \(line.owner) is not in the plan)"); continue }
        let url = dir.appendingPathComponent(path)
        let state = !FileManager.default.fileExists(atPath: url.path) ? ", missing"
            : SystemFileAvailability().isLocal(url) ? "" : ", in the cloud"
        print("(picture: \(path), \"\(line.caption)\"\(state))")
    }
}

/// One line: "ready" or "not ready: <reason>". An item nobody has reviewed says so, and what it names.
func readinessLine(_ store: Store, _ item: Item) -> String {
    let readiness = store.readiness(of: item)
    if readiness.state == .inProgress { return "in progress: \(readiness.reason)" }
    guard readiness.isReady else { return "not ready: \(readiness.reason)" }
    if item.reviewed { return "ready" }
    let open = store.openMentions(of: item)
    return open.isEmpty ? "ready (not reviewed)" : "ready (not reviewed, open mentions: \(open.joined(separator: ", ")))"
}

func row(_ item: Item, _ extra: String? = nil) -> String {
    ([item.id, item.size ?? "-", item.title] + (extra.map { [$0] } ?? [])).joined(separator: "\t")
}

/// Queue annotations share the existing transitive/deduplicated Core count.
func queueRow(_ store: Store, _ item: Item, _ extra: String? = nil) -> String {
    row(item, ([extra].compactMap { $0 } + ["unblocks \(store.unblocks(item.id).count)"]).joined(separator: "\t"))
}

func runSearch(_ arguments: [String]) {
    let args = parse(arguments, options: ["project", "limit", "dir", "store"])
    guard !args.positional.isEmpty else { fail(usage, code: 2) }
    let store = loadStore(location(args.options).url)
    let project = projectFilter(args.options, in: store)
    let query = args.positional.joined(separator: " ")
    var limit = Int.max
    if let text = args.options["limit"] {
        guard let number = Int(text), number > 0 else { fail("refused: bad limit \(text)") }
        limit = number
    }
    let items = store.search(query).filter { project == nil || $0.project == project }
    if jsonOutput {
        emitJSON("search", ["items": items.prefix(limit).map { itemJSON($0, in: store) },
                            "notes": project == nil ? store.searchNotes(query).map(noteJSON) : [],
                            "total": items.count, "remaining": max(0, items.count - limit)])
        return
    }
    for item in items.prefix(limit) { print(row(item, nil)) }
    if items.count > limit { print("(\(items.count - limit) more)") }
    if project == nil {
        for note in store.searchNotes(query) { print("note\t\(note.number)\t\(note.title)") }
    }
}

func runReady(_ arguments: [String]) {
    let unreviewed = arguments.contains("--unreviewed")
    let claiming = arguments.contains("--claim")
    let args = parse(arguments.filter { $0 != "--unreviewed" && $0 != "--claim" }, options: ["project", "runs-on", "limit", "dir", "store", "as", "ttl"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    if !claiming, args.options["as"] != nil || args.options["ttl"] != nil {
        fail("refused: --as and --ttl need --claim")
    }
    var limit = Int.max
    if let text = args.options["limit"] {
        guard let number = Int(text), number > 0 else { fail("refused: bad limit \(text)") }
        limit = number
    }
    if claiming {
        let set = mutate(args.options) {
            try $0.claimReady(project: args.options["project"], runsOn: args.options["runs-on"],
                              unreviewed: unreviewed, as: actor(args.options["as"]), ttl: args.options["ttl"],
                              place: claimPlace(as: actor(args.options["as"])))
        }
        if let set { report(set) } else { print("nothing ready to claim") }
        relabelPane(args.options)
        return
    }
    let store = loadStore(location(args.options).url)
    let project = projectFilter(args.options, in: store)
    let list = store.readyList(project: project, runsOn: args.options["runs-on"])
    // The queue's ready items first, in its order; they are not repeated among the reviewed
    let entries = unreviewed ? list.notReviewed : list.pickOrder
    if jsonOutput {
        emitJSON("ready", ["items": entries.prefix(limit).map { itemJSON($0.item, in: store) },
                           "reviewed": !unreviewed, "total": entries.count,
                           "priority": unreviewed ? 0 : list.priority.count,
                           "remaining": max(0, entries.count - limit), "not_reviewed": list.notReviewed.count,
                           "in_progress": store.items(in: .inProgress, project: project).count])
        return
    }
    var shown = 0
    if !unreviewed, !list.priority.isEmpty {
        print("priority (\(list.priority.count))")
        for entry in list.priority.prefix(limit) {
            print(queueRow(store, entry.item, store.queuePosition(of: entry.id).map { "priority \($0)" }))
        }
        shown = min(limit, list.priority.count)
    }
    let rest = unreviewed ? list.notReviewed : list.reviewed
    if shown < limit {
        print("\(unreviewed ? "not reviewed" : "reviewed") (\(rest.count))")
        for entry in rest.prefix(limit - shown) {
            let open = entry.openMentions.isEmpty ? nil : "open mentions: \(entry.openMentions.joined(separator: ", "))"
            print(queueRow(store, entry.item, unreviewed ? open : nil))
        }
    }
    if entries.count > limit { print("(\(entries.count - limit) more)") }
    if !unreviewed, !list.notReviewed.isEmpty {
        print("\(list.notReviewed.count) more are not reviewed and may be closed or held in their text: bocka ready --unreviewed")
    }
    let active = store.items(in: .inProgress, project: project).count
    if active > 0 { print("\(active) in progress: bocka active") }
}

func runActive(_ arguments: [String]) {
    let args = parse(arguments, options: ["project", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    let storeDir = location(args.options).url
    let store = loadStore(storeDir)
    let claims = store.claims(project: projectFilter(args.options, in: store))
    if claims.isEmpty && !jsonOutput { print("nothing is in progress") }
    // The log is asked for what the claims of this moment need, and no more: it is the largest
    // thing in a plan by far, and this command is run on a timer.
    let leases = ClaimLease.read(storeDir, of: Set(claims.map(\.id)))
    let allClaims = claims.isEmpty ? [] : store.claims()
    let livePanes = claims.isEmpty ? nil : LivePane.read(LivePane.standardFile)
    let places = (claims.isEmpty || livePanes == nil) ? [:] : Live.places(storeDir, of: Set(allClaims.map(\.id)))
    let now = Date()
    if jsonOutput {
        emitJSON("active", ["items": claims.map { item -> [String: Any] in
            var d = itemJSON(item, in: store)
            if let lease = leases[item.id] {
                var l: [String: Any] = ["renewed": lease.renewed, "ttl_seconds": lease.ttl]
                l["overdue_seconds"] = lease.overdue(at: now)
                d["lease"] = l
            }
            if let progress = LiveStatus.of(item, places: places, panes: livePanes, machine: config.machine, now: now, claims: allClaims)?.progress {
                d["progress"] = progress.json
            }
            return d
        }])
        return
    }
    for item in claims {
        let late = leases[item.id]?.overdue(at: now).map { "\tnot renewed for \(ClaimLease.words($0))" } ?? ""
        let prog = LiveStatus.of(item, places: places, panes: livePanes, machine: config.machine, now: now, claims: allClaims)?.progress
            .map { "\t\($0.summary)" } ?? ""
        print(row(item, "\(item.claimedBy ?? "")\t\(item.claimed ?? "")\(late)\(prog)"))
    }
}

/// What has come back (a hold's wake date reached) or expired (a verification past its interval).
func runDue(_ arguments: [String]) {
    let args = parse(arguments, options: ["project", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    let store = loadStore(location(args.options).url)
    let due = store.due(today: Mutator.utcDate(), project: projectFilter(args.options, in: store))
    if jsonOutput {
        emitJSON("due", ["items": due.map { entry -> [String: Any] in
            var d = itemJSON(entry.item, in: store)
            d["due"] = ["kind": entry.kind == .wake ? "wake" : "expired", "date": entry.date, "days_over": entry.daysOver]
            return d
        }])
        return
    }
    if due.isEmpty { print("nothing is due"); return }
    for entry in due {
        print(row(entry.item, "\(entry.kind.rawValue) \(entry.date)\t\(entry.daysOver) days over"))
    }
}

/// The brief a session starts with (Prime.brief), for a session-start hook.
func runPrime(_ arguments: [String]) {
    let args = parse(arguments, options: ["as", "limit", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    var limit = 5
    if let text = args.options["limit"] {
        guard let number = Int(text), number > 0 else { fail("refused: bad limit \(text)") }
        limit = number
    }
    let url = location(args.options).url
    let store = loadStore(url)
    let name = actor(args.options["as"])
    // The brief moves the agent's cursor as bocka changes does; nobody named, nothing is moved.
    let changes = name == Prime.anonymous ? nil : ChangeCursor.look(url, agent: name, config: config)
    if jsonOutput {
        let mine = store.claims().filter { $0.claimedBy == name }
        let ready = store.readyList(runsOn: name).pickOrder
        emitJSON("prime", ["name": name, "claims": mine.map { itemJSON($0, in: store) },
                           "priority": store.priorityQueue().prefix(limit).map { itemJSON($0, in: store) },
                           "ready": ready.prefix(limit).map { itemJSON($0.item, in: store) }, "ready_total": ready.count,
                           "changes": Changes.ownerFirst(changes?.rows ?? []).map(changeJSON),
                           "rules": Prime.rules(name)])
        return
    }
    print(Prime.brief(store, name: name, limit: limit, today: Mutator.utcDate(), changes: changes))
    // A session start puts the label back: Dojo keeps labels only while it runs.
    relabelPane(args.options)
}

func changeJSON(_ row: ChangeRow) -> [String: Any] {
    func value(_ value: LogValue?) -> Any {
        switch value {
        case .text(let text)?: return text
        case .list(let words)?: return words
        case nil: return NSNull()
        }
    }
    return ["time": row.time, "actor": row.actor, "op": row.op, "id": row.id, "owner": row.byOwner, "text": row.text,
            "fields": row.changes.map { ["field": $0.field, "before": value($0.before), "after": value($0.after)] as [String: Any] }]
}

/// What others changed since this agent last looked, newest first. The look moves the agent's
/// cursor; --since lists from a time and leaves the cursor where it is.
func runChanges(_ arguments: [String]) {
    let all = arguments.contains("--all")
    let args = parse(arguments.filter { $0 != "--all" }, options: ["as", "since", "limit", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    // A first look at a busy plan is hundreds of lines: the text keeps to a screen, and --json has them all.
    var limit = 50
    if let text = args.options["limit"] {
        guard let number = Int(text), number > 0 else { fail("refused: bad limit \(text)") }
        limit = number
    }
    let name = actor(args.options["as"])
    let url = location(args.options).url
    let rows: [ChangeRow]
    let from: String
    if let text = args.options["since"] {
        guard let since = Changes.since(text) else {
            fail("refused: bad --since \(text): use 30m, 2h, 2d, a day such as 2026-11-05, or 2026-11-05T13:00Z")
        }
        rows = Changes.rows(ChangeLog.read(url, since: since), excluding: name, all: all)
        from = since
    } else {
        guard name != Prime.anonymous else {
            fail("refused: whose last look? Give --as <name> (or set BOCKA_ACTOR), or --since to list without one")
        }
        (rows, from) = ChangeCursor.look(url, agent: name, config: config, all: all)
    }
    if jsonOutput {
        let kept = args.options["limit"] == nil ? rows : Array(rows.prefix(limit))
        emitJSON("changes", ["name": name, "changes": kept.map(changeJSON), "total": rows.count])
        return
    }
    if rows.isEmpty { print("nothing changed by others since you last looked") }
    for row in rows.prefix(limit) { print(row.line) }
    if rows.count > limit {
        print("(\(rows.count - limit) more: bocka changes --as \(name) --since \(from) --limit \(rows.count)\(all ? " --all" : ""))")
    }
}

/// The pane that hears of the owner's changes to this plan when no claim holder can be named.
func runCoordinator(_ arguments: [String]) {
    let clear = arguments.contains("--clear")
    let args = parse(arguments.filter { $0 != "--clear" }, options: ["dir", "store"])
    guard args.positional.count <= 1, !(clear && !args.positional.isEmpty) else { fail(usage, code: 2) }
    let url = location(args.options).url
    guard StoreFolder.isStore(url) else { fail("refused: \(url.path) is not a plan folder") }
    do {
        if clear {
            try config.setCoordinator(nil, at: url)
            print("no coordinator for this plan on this machine")
        } else if let pane = args.positional.first {
            let clean = pane.trimmingCharacters(in: .whitespaces)
            guard !clean.isEmpty, !clean.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else {
                fail("refused: a pane name is one line of text")
            }
            try config.setCoordinator(clean, at: url)
            print("coordinator: \(clean)")
        } else {
            print(config.coordinator(at: url).map { "coordinator: \($0)" } ?? "no coordinator for this plan on this machine")
        }
    } catch {
        fail("refused: \(error)")
    }
}

func runClaim(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions.union(["ttl"]))
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    let name = actor(args.options["as"])
    let place = claimPlace(as: name)
    report(mutate(args.options) { try $0.claim(args.positional[0], as: name, ttl: args.options["ttl"], place: place) })
    relabelPane(args.options)
}

/// The owner's priority queue. Alone, it lists the queue in order with each item's state, ready
/// or not, since the queue is what matters and not only what is free. With an ID it marks the item:
/// at the end, --first, --before or --after a queued item, or --off takes it out. A mark changes
/// order and display only: nothing else is refused because of it.
func runPrio(_ arguments: [String]) {
    let flags = ["--first", "--off"].filter { arguments.contains($0) }
    let args = parse(arguments.filter { !flags.contains($0) }, options: writeOptions.union(["before", "after"]))
    let places = flags.count + (args.options["before"] == nil ? 0 : 1) + (args.options["after"] == nil ? 0 : 1)
    guard args.positional.count <= 1, places <= 1, args.positional.count == 1 || places == 0 else { fail(usage, code: 2) }
    guard let id = args.positional.first else {
        let store = loadStore(location(args.options).url)
        let queue = store.priorityQueue()
        if jsonOutput {
            emitJSON("prio", ["items": queue.map { itemJSON($0, in: store) }, "total": queue.count])
            return
        }
        print("priority queue (\(queue.count))")
        if queue.isEmpty { print("nothing is queued: bocka prio <ID> puts an item at the end") }
        for (n, item) in queue.enumerated() { print("\(n + 1)\t" + row(item, queueState(store, item))) }
        return
    }
    if jsonOutput { fail("refused: --json lists the queue; a mark prints its line", code: 2) }
    let place: QueuePlace? = if flags == ["--off"] {
        nil
    } else if flags == ["--first"] {
        .first
    } else if let target = args.options["before"] {
        .before(target)
    } else if let target = args.options["after"] {
        .after(target)
    } else {
        .end
    }
    report(mutate(args.options) { try $0.setPriority(id, place) })
}

/// A queued item's state in one word or line: ready, or the state and its reason.
func queueState(_ store: Store, _ item: Item) -> String {
    store.readiness(of: item).stateLine
}

/// Copies a picture into the item's folder and names it in the body. The source file stays where it is.
func runAttach(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions.union(["caption"]))
    guard args.positional.count == 2 else { fail(usage, code: 2) }
    guard let caption = args.options["caption"] else { fail("a picture needs a caption: --caption \"what it shows\"", code: 2) }
    let source = URL(fileURLWithPath: (args.positional[1] as NSString).expandingTildeInPath)
    // Size first, so a file far too large is never read into memory.
    let size = ((try? FileManager.default.attributesOfItem(atPath: source.path))?[.size] as? NSNumber)?.intValue
    guard let size else { fail("cannot read \(source.path)") }
    if size > Pictures.maxBytes {
        fail("refused: the picture is \(size / 1_048_576) MB; the most is \(Pictures.maxBytes / 1_048_576) MB. Scale it first, for example: sips -Z 3000 \(source.lastPathComponent)")
    }
    guard let data = FileManager.default.contents(atPath: source.path) else { fail("cannot read \(source.path)") }
    report(mutate(args.options) { try $0.attachPicture(args.positional[0], bytes: [UInt8](data), caption: caption) })
}

func runDetach(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions)
    guard args.positional.count == 2 else { fail(usage, code: 2) }
    report(mutate(args.options) { try $0.detachPicture(args.positional[0], file: args.positional[1]) })
}

func runRelease(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions)
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    report(mutate(args.options) { try $0.release(args.positional[0]) })
    relabelPane(args.options)
}

func runWaiting(_ arguments: [String]) {
    let args = parse(arguments, options: ["project", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    let store = loadStore(location(args.options).url)
    let project = projectFilter(args.options, in: store)
    let all = store.ownerRequests(project: project)
    let talking = all.filter { $0.kind == .decision && $0.item.ownerDiscuss != nil }
    let requests = all.filter { !talking.contains($0) }
    if jsonOutput {
        func requestData(_ request: OwnerRequest) -> [String: Any] {
            var d = itemJSON(request.item, in: store)
            d["request_kind"] = request.kind.rawValue; d["request_text"] = request.text
            if let waiting = request.alsoWaiting { d["also_waiting"] = readinessJSON(waiting) }
            return d
        }
        emitJSON("waiting", ["needs_owner": requests.map(requestData), "discussions": talking.map(requestData),
                             "owner_problems": store.ownerProblems(project: project).map { itemJSON($0, in: store) },
                             "held": store.items(in: .held, project: project).map { itemJSON($0.item, in: store) },
                             "blocked": store.items(in: .blocked, project: project).map { itemJSON($0.item, in: store) }])
        return
    }
    print("needs the owner (\(requests.count))")
    for request in requests {
        let also = request.alsoWaiting.map { ", also \($0.reason)" } ?? ""
        let missing = request.kind == .decision && request.item.lacksOptions ? " (no options yet)" : ""
        print(queueRow(store, request.item, "\(request.kind.rawValue): \(request.text)\(missing)\(also)"))
    }
    print("the owner wants to discuss (\(talking.count))")
    for request in talking {
        let said = request.item.discussion.map { "\($0.date)\($0.comment.map { ": \($0)" } ?? "")" } ?? ""
        print(queueRow(store, request.item, "\(said). Asked: \(request.text)"))
    }
    let problems = store.ownerProblems(project: project)
    print("the owner reported a problem (\(problems.count))")
    for item in problems {
        print(queueRow(store, item, item.problem.map { "\($0.date): \($0.comment)" } ?? ""))
    }
    for state in [Readiness.State.held, .blocked] {
        let found = store.items(in: state, project: project)
        print("\(state.rawValue) (\(found.count))")
        let today = Mutator.utcDate()
        for entry in found { print(queueRow(store, entry.item, store.readiness(of: entry.item, today: today).reason)) }
    }
}

func runList(_ arguments: [String]) {
    let args = parse(arguments, options: ["project", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    let store = loadStore(location(args.options).url)
    func walk(_ item: Item, depth: Int) {
        let pad = String(repeating: "  ", count: depth)
        print("\(pad)\(item.id)\t\(item.status.rawValue)\t\(item.size ?? "-")\t\(item.title)")
        for child in store.children(of: item.id) { walk(child, depth: depth + 1) }
    }
    let only = projectFilter(args.options, in: store)
    if jsonOutput { emitJSON("list", ["items": store.planOrder(project: only).map { itemJSON($0, in: store) }]); return }
    for project in store.projects where only == nil || only == project.id {
        walk(project, depth: 0)
    }
}

func noteLine(_ note: Note) -> String { "\(note.number)\t\(note.title)" }

func runNotes(_ arguments: [String]) {
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    for note in loadStore(location(args.options).url).notes { print(noteLine(note)) }
}

/// The one note a query names, or the refusal that lists the candidates.
func oneNote(_ store: Store, _ query: String) -> Note {
    let found = store.notes(matching: query)
    if store.notes.isEmpty { fail("refused: this plan has no notes") }
    guard found.count == 1, let note = found.first else {
        let lead = found.isEmpty ? "no note matches \(query). The notes:" : "\(found.count) notes match \(query):"
        fail("refused: \(lead)\n" + (found.isEmpty ? store.notes : found).map(noteLine).joined(separator: "\n"))
    }
    return note
}

/// `note set` and `note retire` are commands only in full: the words alone are a lookup, since a title
/// can hold them. A retire takes the number and never text, so no lookup can turn into one.
func runNote(_ arguments: [String]) {
    let writing = parse(arguments, options: writeOptions)
    if writing.positional.count >= 3, writing.positional[0] == "set" {
        runNoteSet(writing)
        return
    }
    if writing.positional.count == 2, writing.positional[0] == "retire", let number = Int(writing.positional[1]) {
        let store = loadStore(location(writing.options).url)
        guard let note = store.notes.first(where: { Int($0.number) == number }) else { fail("refused: no note \(number)") }
        report(mutate(writing.options) { try $0.retireNote(note.name) })
        return
    }
    let args = parse(arguments, options: ["dir", "store"])
    guard args.positional.count == 1 else { fail(usage, code: 2) }
    let note = oneNote(loadStore(location(args.options).url), args.positional[0])
    print(note.body, terminator: note.body.hasSuffix("\n") ? "" : "\n")
}

func runNoteSet(_ args: (positional: [String], options: [String: String])) {
    let fields = keyValues(args.positional.dropFirst(2))
    if let key = Set(fields.keys).subtracting(["title", "body", "body+", "replace_body"]).sorted().first { fail("refused: cannot set \(key) on a note") }
    if bodyFields(fields) > 1 { fail("refused: set one of body=, body+= and replace_body=") }
    let name = oneNote(loadStore(location(args.options).url), args.positional[1]).name
    let edit = NoteEdit(title: fields["title"], body: fields["body"] ?? fields["replace_body"], bodyAddition: fields["body+"],
                        keepsBody: fields["body"] != nil)
    report(mutate(args.options) { try $0.editNote(name, edit) })
}

func runExport(_ arguments: [String]) {
    var exportOptions = ExportOptions()
    exportOptions.bodies = arguments.contains("--bodies")
    let args = parse(arguments.filter { $0 != "--bodies" }, options: ["project", "runs-on", "closed-days", "into", "dir", "store"])
    guard args.positional.isEmpty else { fail(usage, code: 2) }
    let url = location(args.options).url
    let store = loadStore(url)
    exportOptions.project = args.options["project"]
    exportOptions.runsOn = args.options["runs-on"]
    if let project = exportOptions.project, store.item(project)?.kind != .project { fail("refused: no project \(project)") }
    if let text = args.options["closed-days"] {
        guard let days = Int(text), days >= 0 else { fail("refused: bad closed-days \(text)") }
        exportOptions.closedDays = days
    }
    let output = Export.render(store, log: ChangeLog.read(url), options: exportOptions)
    guard let into = args.options["into"] else {
        print(output.text, terminator: "")
        return
    }
    do {
        print(try Export.write(output, from: store, into: URL(fileURLWithPath: into)).summary)
    } catch {
        fail("refused: \(error)")
    }
}

func runLog(_ arguments: [String]) {
    let args = parse(arguments, options: ["since", "limit", "dir", "store"])
    guard args.positional.count <= 1 else { fail(usage, code: 2) }
    var limit = 50
    if let text = args.options["limit"] {
        guard let number = Int(text), number > 0 else { fail("refused: bad limit \(text)") }
        limit = number
    }
    if let since = args.options["since"] {
        // Log times are ISO 8601 and compared as text, so anything else would silently match nothing.
        let shape = #"^\d{4}-\d{2}-\d{2}(T\d{2}:\d{2}(:\d{2})?Z?)?$"#
        guard since.range(of: shape, options: .regularExpression) != nil else {
            fail("refused: bad date \(since): use a day such as 2026-11-05, or 2026-11-05T13:00Z")
        }
    }
    let url = location(args.options).url
    let entries = ChangeLog.read(url, id: args.positional.first, since: args.options["since"], limit: limit)
    if entries.isEmpty, let id = args.positional.first, let store = try? keptLoad(url),
       store.item(id) == nil, !store.retired.contains(id) {
        fail("refused: no item \(id)")
    }
    if jsonOutput {
        do {
            let data = try JSONEncoder().encode(entries)
            emitJSON("log", ["entries": try JSONSerialization.jsonObject(with: data)])
        } catch { fail("cannot encode log JSON: \(error)") }
        return
    }
    if entries.isEmpty { print("no changes logged") }
    for entry in entries {
        print(ChangeLog.headline(entry))
        for line in ChangeLog.lines(entry, id: args.positional.first) { print("  \(line)") }
    }
}

/// Runs one operation, turning a refusal into a one-line reason and a non-zero exit.
///
/// A command is one intention ("set this field", "make a child here"), read from a snapshot taken
/// before the write lock. When another writer got in between, the snapshot is stale and the layer
/// refuses with "changed on disk". Nothing was written, so the command loads again and tries again:
/// the second look validates against what is there now, and may still refuse for a real reason
/// (the item was claimed, closed, moved). Only a writer that keeps losing gives up.
var askedDojo: String??

/// The change log's name for this command. Dojo is asked once, however many times a write retries.
func actor(_ flag: String?) -> String {
    Actor.resolve(flag: flag, environment: environment, pane: {
        if askedDojo == nil { askedDojo = .some(Actor.askDojo()) }
        return askedDojo ?? nil
    })
}

/// The Dojo pane this command runs in, for its claim's log line: the relay's pane, else this pane
/// as Dojo names it now, else the name it started with. Nil outside Dojo.
/// The pane a claim made under `name` is logged with: this pane, only when the claim is made under the
/// pane's own name. A claim for another worker (`--as helper` from the coordinator's pane) has none: its
/// work is not done here, so it neither labels this pane nor reads as this pane's in In progress or in the push of the owner's changes.
func claimPlace(as name: String) -> ClaimPlace? {
    claimPlace().flatMap { $0.pane == name ? $0 : nil }
}

func claimPlace() -> ClaimPlace? {
    var pane = isRelay ? environment["RELAY_PANE"] : nil
    if !isRelay, let started = environment["DOJO_PANE"], !started.isEmpty {
        if askedDojo == nil { askedDojo = .some(Actor.askDojo()) }
        pane = (askedDojo ?? nil) ?? started
    }
    guard let pane, !pane.isEmpty, let machine = config.machine else { return nil }
    return ClaimPlace(pane: pane, machine: machine)
}

/// Run in a Dojo pane, a command that takes, ends or starts work sets the pane's label to what
/// it holds (`Live.label`), through Dojo's own `dojo label`. Outside a pane, or from the relay (a remote
/// pane's label needs that pane's own token), nothing happens.
func relabelPane(_ options: [String: String]) {
    guard !isRelay, environment["DOJO_TOKEN"]?.isEmpty == false, let place = claimPlace() else { return }
    let url = location(options).url
    guard let store = try? keptLoad(url) else { return }
    DojoLabel.set(Live.label(Live.claims(from: place, store: store, places: Live.places(url, of: Set(store.claims().map(\.id))))))
}

func mutate<Result>(_ options: [String: String], _ operation: (inout Mutator) throws -> Result) -> Result {
    let attempts = 20
    for attempt in 1...attempts {
        do {
            let name = actor(options["as"])
            let url = location(options).url
            var mutator = try Mutator(dir: url, actor: name, keeper: ReadKeeper.commandLine(for: url, environment: environment))
            mutator.relayed = isRelay
            // From the command line a done carries evidence, unless the owner writes it
            mutator.requiresEvidence = name != Actor.app
            let set = try operation(&mutator)
            if let failure = mutator.logFailure {
                FileHandle.standardError.write(Data("warning: the change is made but the log line was not written: \(failure)\n".utf8))
            }
            return set
        } catch MutationError.changedOnDisk where attempt < attempts {
            // A short, uneven pause, so writers that collided do not collide again in step.
            Thread.sleep(forTimeInterval: Double.random(in: 0.005...0.04))
        } catch {
            fail("refused: \(error)")
        }
    }
    fail("refused: the plan kept changing under this command; try again")
}

func report(_ set: ChangeSet) {
    print(set.isEmpty && set.operation != "renew" ? "no change" : set.summary)
}

let writeOptions: Set<String> = ["dir", "store", "as"]

func runProject(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions)
    guard args.positional.count == 3, args.positional[0] == "new" else { fail(usage, code: 2) }
    let set = mutate(args.options) { try $0.createProject(args.positional[1], title: args.positional[2]) }
    print(set.createdID ?? "")
}

func keyValues(_ pairs: ArraySlice<String>) -> [String: String] {
    var fields: [String: String] = [:]
    for pair in pairs {
        guard let equals = pair.firstIndex(of: "=") else { fail("not key=value: \(pair)", code: 2) }
        fields[String(pair[..<equals])] = String(pair[pair.index(after: equals)...])
    }
    return fields
}

func bodyFields(_ fields: [String: String]) -> Int {
    ["body", "body+", "replace_body"].filter { fields[$0] != nil }.count
}

func runSet(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions)
    guard args.positional.count >= 2 else { fail(usage, code: 2) }
    let fields = keyValues(args.positional.dropFirst())
    let id = args.positional[0]
    if let status = fields["status"] {
        guard Set(fields.keys).isSubset(of: ["status", "note", "evidence"]) else { fail("refused: set status, note and evidence on their own") }
        guard let parsed = ItemStatus(rawValue: status) else { fail("refused: bad status \(status)") }
        let evidence = fields["evidence"].map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        report(mutate(args.options) { try $0.setStatus(id, parsed, note: fields["note"], evidence: evidence) })
        // A close ends the claim: the pane's label follows.
        relabelPane(args.options)
        return
    }
    if let question = fields["owner_decision"] {
        guard Set(fields.keys).isSubset(of: ["owner_decision", "owner_options"]) else { fail("refused: set owner_decision and owner_options on their own") }
        let options = OwnerOptions.parse(fields["owner_options"])
        report(mutate(args.options) { try $0.setOwnerDecision(id, question.isEmpty ? nil : question, options: options) })
        return
    }
    let waiting: [String: (inout Mutator, String, String?) throws -> ChangeSet] = [
        "hold": { try $0.setHold($1, $2) },
        "owner_action": { try $0.setOwnerAction($1, $2) },
    ]
    if let text = fields["hold"] {
        // A hold may carry the date it comes back on
        guard Set(fields.keys).isSubset(of: ["hold", "hold_until"]) else { fail("refused: set hold and hold_until on their own") }
        report(mutate(args.options) { try $0.setHold(id, text.isEmpty ? nil : text, until: fields["hold_until"]) })
        return
    }
    if let key = fields.keys.sorted().first(where: { waiting[$0] != nil }), let operation = waiting[key], let text = fields[key] {
        guard fields.count == 1 else { fail("refused: set \(key) on its own") }
        report(mutate(args.options) { try operation(&$0, id, text.isEmpty ? nil : text) })
        return
    }
    if let text = fields["owner_problem"] {
        guard fields.count == 1 else { fail("refused: set owner_problem on its own") }
        guard text.isEmpty else { fail("refused: only the owner reports a problem, in the app; owner_problem= clears it") }
        report(mutate(args.options) { try $0.clearOwnerProblem(id) })
        return
    }
    if let text = fields["owner_options"] {
        guard fields.count == 1 else { fail("refused: set owner_options on its own") }
        report(mutate(args.options) { try $0.setOwnerOptions(id, OwnerOptions.parse(text)) })
        return
    }
    let unknown = Set(fields.keys).subtracting(["title", "size", "body", "body+", "replace_body", "runs_on", "repos", "reviewed", "markers", "evidence",
                                                         "hold_until", "verified", "verify_every"])
    if let key = unknown.sorted().first { fail("refused: cannot set \(key)") }
    if bodyFields(fields) > 1 { fail("refused: set one of body=, body+= and replace_body=") }
    func words(_ key: String) -> [String]? {
        fields[key].map { $0.split(separator: ",", omittingEmptySubsequences: false).map(String.init).filter { !$0.isEmpty } }
    }
    var edit = ItemEdit(title: fields["title"], body: fields["body"] ?? fields["replace_body"], bodyAddition: fields["body+"],
                        keepsBody: fields["body"] != nil, runsOn: words("runs_on"), repos: words("repos"), markers: words("markers"),
                        evidence: words("evidence"), holdUntil: fields["hold_until"], verified: fields["verified"],
                        verifyEvery: fields["verify_every"])
    if let size = fields["size"] { edit.size = .some(size.isEmpty ? nil : size) }
    if let reviewed = fields["reviewed"] {
        guard reviewed == "true" || reviewed == "false" else { fail("refused: reviewed must be true or false") }
        edit.reviewed = reviewed == "true"
    }
    report(mutate(args.options) { try $0.edit(id, edit) })
}

func runNew(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions.union(["parent", "title", "size"]))
    guard args.positional.isEmpty, let parent = args.options["parent"], let title = args.options["title"] else { fail(usage, code: 2) }
    let set = mutate(args.options) { try $0.create(parent: parent, title: title, size: args.options["size"]) }
    print(set.createdID ?? "")
}

/// An archived item back under its retired ID (Mutator.revive): title, body and parent given.
func runRevive(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions.union(["parent", "title", "body", "size"]))
    guard args.positional.count == 1, let parent = args.options["parent"], let title = args.options["title"] else { fail(usage, code: 2) }
    let set = mutate(args.options) {
        try $0.revive(args.positional[0], parent: parent, title: title, body: args.options["body"] ?? "", size: args.options["size"])
    }
    print(set.createdID ?? "")
}

func runMove(_ arguments: [String]) {
    let args = parse(arguments, options: writeOptions.union(["parent", "before", "after"]))
    guard args.positional.count == 1, let parent = args.options["parent"] else { fail(usage, code: 2) }
    if args.options["before"] != nil, args.options["after"] != nil { fail(usage, code: 2) }
    var position = Position.end
    if let target = args.options["before"] { position = .before(target) }
    if let target = args.options["after"] { position = .after(target) }
    report(mutate(args.options) { try $0.move(args.positional[0], parent: parent, position) })
}

func runLink(_ arguments: [String], remove: Bool) {
    let args = parse(arguments, options: writeOptions)
    guard args.positional.count == 3 else { fail(usage, code: 2) }
    guard let type = LinkType(rawValue: args.positional[1]) else { fail("refused: bad link type \(args.positional[1])") }
    let (id, target) = (args.positional[0], args.positional[2])
    report(mutate(args.options) { remove ? try $0.unlink(id, type, target) : try $0.link(id, type, target) })
}

/// Dojo's relay: the words of a pane on another host, under the pane's name. See `RelayPolicy`.
func runRelay(_ words: [String]) {
    let pane: String
    let request: RelayRequest
    do {
        pane = try RelayPolicy.pane(environment["RELAY_PANE"])
        request = try RelayPolicy.request(words)
    } catch {
        fail("refused: \(error)", code: 2)
    }
    let options = ["as": pane]
    func marked(_ text: String?) -> String? {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return text }
        return RelayPolicy.attributed(text, pane: pane)
    }
    switch request {
    case .ready: runReady([])
    case .active: runActive([])
    case .show(let id): runShow([id])
    case .claim(let id): report(mutate(options) { try $0.claim(id, as: pane, place: claimPlace(as: pane)) })
    case .changes: runChanges(["--as", pane])
    case .release(let id): report(mutate(options) { try $0.release(id) })
    case .status(let id, let status, let note, let evidence):
        report(mutate(options) { try $0.setStatus(id, status, note: marked(note), evidence: evidence) })
    case .addition(let id, let text):
        var edit = ItemEdit()
        edit.bodyAddition = marked(text)
        report(mutate(options) { try $0.edit(id, edit) })
    }
}

var arguments = Array(CommandLine.arguments.dropFirst())
if isRelay {
    runRelay(arguments)
    exit(0)
}
// An empty --as would fall through to the next source of a name and log the change under it.
if let flag = arguments.firstIndex(of: "--as"), flag + 1 < arguments.count,
   arguments[flag + 1].trimmingCharacters(in: .whitespaces).isEmpty {
    fail("refused: --as needs a name")
}
guard !arguments.isEmpty else { fail(usage, code: 2) }
let command = arguments.removeFirst()
forwardIfRemote(command, arguments)
jsonOutput = arguments.contains("--json")
if jsonOutput {
    guard ["list", "show", "ready", "waiting", "active", "log", "search", "prime", "due", "changes", "prio"].contains(command) else {
        fail("refused: --json is available on list, show, ready, waiting, active, log, search, prime, due, changes and prio", code: 2)
    }
    if command == "ready", arguments.contains("--claim") {
        fail("refused: --json is for the ready list, not --claim", code: 2)
    }
    arguments.removeAll { $0 == "--json" }
}
switch command {
case "--version":
    print("bocka \(BockaVersion.current)")
case "help", "--help", "-h":
    print(usage, terminator: "")
case "init": runInit(arguments)
case "use": runUse(arguments)
case "where": runWhere(arguments)
case "remote": runRemote()
case "copy": runCopy(arguments)
case "rename": runRename(arguments)
case "log": runLog(arguments)
case "project": runProject(arguments)
case "import": runImport(arguments)
case "check": runCheck(arguments)
case "show": runShow(arguments)
case "list": runList(arguments)
case "search": runSearch(arguments)
case "ready": runReady(arguments)
case "waiting": runWaiting(arguments)
case "prio": runPrio(arguments)
case "active": runActive(arguments)
case "prime": runPrime(arguments)
case "changes": runChanges(arguments)
case "coordinator": runCoordinator(arguments)
case "due": runDue(arguments)
case "claim": runClaim(arguments)
case "release": runRelease(arguments)
case "export": runExport(arguments)
case "notes": runNotes(arguments)
case "note": runNote(arguments)
case "set": runSet(arguments)
case "new": runNew(arguments)
case "revive": runRevive(arguments)
case "move": runMove(arguments)
case "attach": runAttach(arguments)
case "detach": runDetach(arguments)
case "link": runLink(arguments, remove: false)
case "unlink": runLink(arguments, remove: true)
default: fail(usage, code: 2)
}
