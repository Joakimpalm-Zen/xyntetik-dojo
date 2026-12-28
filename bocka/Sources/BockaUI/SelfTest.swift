import AppKit
import BockaCore
import Foundation

/// `--selftest-edit`: every flow of the app, with no input, through the functions the buttons call.
/// A click once crashed the app where no test could see it, so this runs in the real window, on
/// scratch stores of its own, and lets SwiftUI draw after each step. It never opens a real store.
/// It prints each failure and exits 1, or exits 0; a trap ends it with the signal's exit code.
struct SelfTestProblem: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

final class SelfTest {
    static var isRequested: Bool {
        !Headless.hosted && !Set(ProcessInfo.processInfo.arguments).isDisjoint(with: ["--selftest-edit", "--selftest-walk"])
    }

    private struct Step {
        var name: String
        var action: () throws -> Void
        var expect: () -> String?
    }

    private let model: AppModel
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-selftest-\(UUID().uuidString)")
    private var steps: [Step] = []
    private var failures: [String] = []
    private var plan: URL { root.appendingPathComponent("plan") }
    private var other: Mutator?
    private static let pair = [OwnerOption("Keep it", why: "it costs nothing"), OwnerOption("Drop it")]
    private var emptySegment: String?

    private static var running: SelfTest?

    private init(model: AppModel) {
        self.model = model
    }

    static func armIfRequested(_ model: AppModel) {
        guard isRequested, running == nil else { return }
        let test = SelfTest(model: model)
        running = test
        test.build()
        DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
            print("selftest FAILED: no end after 180 s, at step \(test.next) of \(test.steps.count)")
            exit(1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { test.advance() }
    }

    private var next = 0
    /// How long a step's command may wait for the pane.
    private var deadline = Date()
    private var sawWindowOnScreen = false

    private var isFrontmost: Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    /// One step, then a pause so SwiftUI draws the new state before the next one.
    private func advance() {
        guard next < steps.count else { return finish() }
        let step = steps[next]
        next += 1
        deadline = Date().addingTimeInterval(5)
        do {
            try step.action()
        } catch {
            failures.append("\(step.name): threw \(error)")
        }
        settled { [self] in
            if let problem = step.expect() { failures.append("\(step.name): \(problem)") }
            // A run with no person must never reach the screen. Stop at once if it did.
            if !Headless.windowsOnScreen.isEmpty || isFrontmost {
                failures.append("\(step.name): the run reached the screen: \(Headless.windowsOnScreen.map(\.frame)), frontmost \(isFrontmost)")
                return finish()
            }
            advance()
        }
    }

    /// After the pause, and once the pane has taken its command: on a busy machine SwiftUI can draw
    /// later than the pause, and the next step's command would replace one not yet read.
    private func settled(_ then: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [self] in
            if model.editCommand != nil || awaited?() == false, Date() < deadline {
                settled(then)
            } else {
                awaited = nil
                then()
            }
        }
    }

    /// What a step waits for before it is checked, when it comes from another thread: set by the step's
    /// action, asked after each pause until it holds or the step's five seconds are over. It cannot be
    /// waited for inside the action: the steps run from the main queue, and what a thread sends to the
    /// main queue is not taken while a step is still running, however the step waits.
    private var awaited: (() -> Bool)?

    private func finish() {
        try? FileManager.default.removeItem(at: root)
        // The measure of the large plan, in one line beside the verdict, or that it was not reached.
        print(pausesSaid ?? "selftest: pauses not measured")
        print(failures.isEmpty ? "selftest: ok, \(steps.count) steps" : "selftest: \(failures.count) of \(steps.count) steps failed")
        // Last, so the tail of the output names them.
        for failure in failures { print("selftest FAILED: \(failure)") }
        exit(failures.isEmpty ? 0 : 1)
    }

    private func step(_ name: String, _ expect: @escaping () -> String? = { nil }, _ action: @escaping () throws -> Void) {
        steps.append(Step(name: name, action: action, expect: expect))
    }

    // MARK: Reading

    private func item(_ id: String) -> Item? { model.store.item(id) }

    private func noMessage() -> String? { model.message.map { "unexpected message: \($0)" } }

    private func refused(_ text: String) -> () -> String? {
        { [self] in
            guard let message = model.message else { return "expected a refusal, and no message came" }
            return message.contains(text) ? nil : "expected \(text), got: \(message)"
        }
    }

    private func check(_ condition: @autoclosure @escaping () -> Bool, _ problem: String) -> () -> String? {
        { [self] in condition() ? noMessage() : "\(problem)\(model.message.map { " (\($0))" } ?? "")" }
    }

    /// An operation, then undo and redo of it, each drawn and each checked.
    private func undoable(_ name: String, done: @autoclosure @escaping () -> Bool, undone: @autoclosure @escaping () -> Bool, _ action: @escaping () -> Void) {
        step(name, check(done(), "did not take effect"), action)
        step("\(name), undo", check(undone(), "undo did not restore it")) { self.model.undo() }
        step("\(name), redo", check(done(), "redo did not repeat it")) { self.model.redo() }
    }

    private func write(_ text: String, to path: String, in dir: URL? = nil) throws {
        let url = (dir ?? plan).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A second writer, as an agent or a sync client would be.
    private func outside(_ change: (inout Mutator) throws -> ChangeSet) throws {
        var writer = try Mutator(dir: plan, actor: "other")
        _ = try change(&writer)
        model.reloadFromDisk()
    }

    // MARK: The flows

    private func build() {
        startEmpty()
        look()
        makeItems()
        statuses()
        waiting()
        claims()
        leafSegments()
        priorityQueue()
        detailPane()
        flatRows()
        decisionQueue()
        picklist()
        ownerActions()
        pictures()
        overviewPane()
        editing()
        moving()
        links()
        lists()
        keys()
        clicks()
        counters()
        unsavedEdits()
        conflictCopies()
        statusNotes()
        sheets()
        oddItems()
        threads()
        outsideWriters()
        pushes()
        liveLink()
        brokenStores()
        planKeepsItsPlace()
        pauses()
        walkARealCopy()
    }

    private func startEmpty() {
        step("no window on a screen, and this app is not frontmost", { [self] in
            if NSApp.windows.filter(\.isVisible).isEmpty { return "no window exists, so nothing was tested" }
            return isFrontmost ? "this app became frontmost" : nil
        }) {}
        step("the welcome view with no store", check(!self.model.hasStore, "a store is open")) {}
        step("create and open an empty plan", check(self.model.hasStore && self.model.store.projects.isEmpty, "the plan did not open")) { [self] in
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            try StoreFolder.create(at: plan, name: "Self-test")
            model.open(plan, remember: false)
        }
        step("an empty plan has nothing to select", check(self.model.selectedItem == nil, "something is selected")) { [self] in
            model.sidebar = .ready
        }
        for entry in [SidebarEntry.inProgress, .needsYou] {
            step("sidebar on an empty plan: \(entry)", noMessage) { self.model.sidebar = entry }
        }
    }

    /// The first pair below the bar, by default the usual one for small text, or nil.
    private func lowContrast(_ pairs: [(String, NSColor, String, NSColor)], bar: CGFloat = 4.5) -> String? {
        for (name, tone, ground, colour) in pairs where Theme.contrast(tone, colour) < bar {
            return "\(name) on \(ground): \(String(format: "%.2f", Theme.contrast(tone, colour)))"
        }
        return nil
    }

    /// The toggle ends where the list's controls begin, with the sidebar open.
    private func toggleAtSidebarEdge() -> String? {
        guard let toggle = sidebarToggleFrame, let controls = model.listControlsFrame else { return "no toggle" }
        return controls.minX >= 180 && toggle.maxX <= controls.minX && controls.minX - toggle.maxX <= 30 ? nil : "toggle \(toggle), controls \(controls)"
    }

    /// Where the system's sidebar toggle is, in the window.
    private var sidebarToggleFrame: NSRect? {
        guard let view = window?.toolbar?.items.first(where: { $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar") })?.view else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    private func look() {
        step("the window is on paper", { [self] in
            guard let window = NSApp.windows.first(where: \.isVisible) else { return "no window" }
            guard window.backgroundColor.usingColorSpace(.sRGB) == Theme.bg.usingColorSpace(.sRGB) else { return "background \(window.backgroundColor)" }
            guard window.titleVisibility == .hidden, window.titlebarAppearsTransparent else { return "the title bar is not dressed" }
            return window.title == "Xyntetik Bocka" ? nil : "the window lost its title: \(window.title)"
        }) {}
        step("the list's controls sit over the list, not the detail pane", { [self] in
            guard let controls = model.listControlsFrame, let detail = model.detailPaneFrame else { return "no frames" }
            return controls.width > 0 && controls.maxX <= detail.minX ? nil : "controls \(controls), detail \(detail)"
        }) {}
        step("every text tone reaches 4.5:1 on bg, surface, paper and a selected row", { [self] in
            let selected = Theme.over(Theme.bg, Theme.teal, alpha: Theme.selectedWash)
            let grounds = [("bg", Theme.bg), ("surface", Theme.surface), ("paper", Theme.paper), ("selected", selected)]
            let tones = [("ink", Theme.ink), ("muted", Theme.muted), ("brand", Theme.brand), ("tealInk", Theme.tealInk), ("coralInk", Theme.coralInk), ("blue", Theme.blue)]
            return lowContrast(tones.flatMap { tone in grounds.map { (tone.0, tone.1, $0.0, $0.1) } })
        }) {}
        step("every badge reads on its own ground", { [self] in
            let badges: [(String, BadgeTone)] = [("claim", .claim), ("held", .held), ("blocked", .blocked), ("owner", .owner), ("neutral", .neutral)]
            return lowContrast(badges.map { ($0.0, $0.1.text, "its wash", Theme.over(Theme.paper, $0.1.wash.tone, alpha: $0.1.wash.alpha)) })
        }) {}
        step("the x of the wordmark reaches 3:1 as large text, on bg, surface and paper", { [self] in
            lowContrast([("bg", Theme.bg), ("surface", Theme.surface), ("paper", Theme.paper)].map { ("wordmarkX", Theme.wordmarkX, $0.0, $0.1) }, bar: 3)
        }) {}
        step("a default button's white label reads on the tint", { [self] in lowContrast([("white", NSColor.white, "the tint", Theme.controlTint)]) }) {}
        step("the banner reads on coral", { [self] in lowContrast([("ink", Theme.ink, "coral", Theme.coral)]) }) {}
        step("all three columns show at the start", { [self] in
            guard let controls = model.listControlsFrame else { return "no controls" }
            return controls.minX >= 180 ? nil : "the sidebar is shut: controls at \(controls.minX)"
        }) {}
        step("the sidebar toggle sits at the right edge of the sidebar", toggleAtSidebarEdge) {}
        step("collapsed, the toggle is still in the bar, clear of the window buttons", { [self] in
            guard let toggle = sidebarToggleFrame, let controls = model.listControlsFrame else { return "no toggle" }
            guard controls.minX < 180 else { return "the sidebar did not collapse" }
            guard window?.toolbar?.visibleItems?.contains(where: { $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar") }) == true else { return "it went to the overflow" }
            return toggle.minX >= 70 && toggle.maxX <= controls.minX ? nil : "toggle \(toggle), controls \(controls)"
        }) { self.model.columnVisibility = .doubleColumn }
        step("back open, it returns to the edge", toggleAtSidebarEdge) { self.model.columnVisibility = .all }
        step("the mark and name are in the title bar", check(self.model.titleItemShown, "no title item")) {}
        step("the appearance stays aqua under a dark setting", { [self] in
            NSApp.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? nil : "\(NSApp.effectiveAppearance.name)"
        }) {
            NSApp.appearance = NSAppearance(named: .darkAqua)
            Theme.dress()
        }
    }

    private func makeItems() {
        step("new project", check(self.item("T") != nil && self.model.sidebar == .project("T"), "no project T")) { [self] in
            model.answer(.newProject, with: "T", second: "First")
        }
        step("a bad project ID is refused", refused("capital letters")) { self.model.answer(.newProject, with: "t1", second: "Bad") }
        step("new project, second", check(self.item("U") != nil, "no project U")) { [self] in
            model.message = nil
            model.answer(.newProject, with: "U", second: "Second")
        }
        step("new items", check(self.item("T1.1.1") != nil && self.item("U1.1") != nil, "the tree is not there")) { [self] in
            for (parent, title) in [("T", "Segment"), ("T1", "Alpha"), ("T1", "Beta"), ("T1", "Gamma"), ("T1.1", "Task"), ("U", "Other"), ("U1", "Delta")] {
                model.answer(.newItem(parent: parent), with: title)
            }
        }
        step("a new item with no title is refused", refused("the title is empty")) { self.model.answer(.newItem(parent: "T1"), with: "  ") }
        undoable("new item", done: self.item("T1.4") != nil, undone: self.item("T1.4") == nil) { [self] in
            model.message = nil
            model.answer(.newItem(parent: "T1"), with: "Short lived")
        }
        step("undo leaves the new item selected and gone", check(self.item("T1.4") == nil, "T1.4 is still there")) { [self] in
            model.selectedItem = "T1.4"
            model.undo()
        }
        step("redo for the rest of the test", noMessage) { self.model.redo() }
        step("select an item", check(self.model.editorOpen == false, "the editor is open")) { self.model.jump(to: "T1.2") }
    }

    private func statuses() {
        undoable("status done, the glyph", done: self.item("T1.2")?.status == .done, undone: self.item("T1.2")?.status == .open) { [self] in
            if let target = item("T1.2") { model.toggleStatus(target) }
        }
        step("status back to open, the glyph", check(self.item("T1.2")?.status == .open, "still done")) { [self] in
            if let target = item("T1.2") { model.toggleStatus(target) }
        }
        step("status with a note asks for it", check(self.model.prompt != nil, "no prompt")) { [self] in
            if let target = item("T1.2") { model.choose(.partial, for: target) }
        }
        undoable("status with a note", done: self.item("T1.2")?.statusNote == "the rest", undone: self.item("T1.2")?.status == .open) { [self] in
            model.prompt = nil
            model.answer(.statusNote(id: "T1.2", status: .partial), with: "the rest")
        }
        step("a status needing a note is refused without one", refused("needs a note")) { [self] in
            model.answer(.statusNote(id: "T1.3", status: .killed), with: "")
        }
        step("clear the refusal", noMessage) { [self] in
            model.message = nil
            if let target = item("T1.2") { model.choose(.open, for: target) }
        }
        step("a project's status is refused", refused("is a project")) { [self] in
            if let target = item("T") { model.toggleStatus(target) }
        }
        step("clear", noMessage) { self.model.message = nil }
    }

    private func waiting() {
        step("put on hold asks", check(self.model.prompt != nil, "no prompt")) { self.model.prompt = .hold(id: "T1.1") }
        undoable("hold set", done: self.item("T1.1")?.hold == "no box", undone: self.item("T1.1")?.hold == nil) { [self] in
            model.prompt = nil
            model.answer(.hold(id: "T1.1"), with: "no box")
        }
        step("a child shows the inherited hold", check(self.model.store.readiness(of: "T1.1.1")?.state == .held, "not held")) { self.model.jump(to: "T1.1.1") }
        undoable("hold released", done: self.item("T1.1")?.hold == nil, undone: self.item("T1.1")?.hold == "no box") { [self] in
            model.perform { try $0.setHold("T1.1", nil) }
        }
        step("an empty hold is refused", refused("needs a reason")) { self.model.answer(.hold(id: "T1.1"), with: " ") }
        step("clear", noMessage) { self.model.message = nil }
        undoable("owner decision", done: self.item("T1.3")?.ownerDecision == "Which?", undone: self.item("T1.3")?.ownerDecision == nil) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", "Which?", options: SelfTest.pair) }
        }
        step("needs you lists it", check(self.model.requests.contains { $0.item.id == "T1.3" }, "not listed")) { self.model.sidebar = .needsYou }
        step("owner decision cleared", check(self.item("T1.3")?.ownerDecision == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", nil) }
        }
        undoable("owner action", done: self.item("T1.3")?.ownerAction == "Sign", undone: self.item("T1.3")?.ownerAction == nil) { [self] in
            model.perform { try $0.setOwnerAction("T1.3", "Sign") }
        }
        step("owner action cleared", check(self.item("T1.3")?.ownerAction == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerAction("T1.3", nil) }
        }
        step("a marker comes from outside", check(self.item("T1.3")?.markers == ["hold"], "no marker")) { [self] in
            try outside { try $0.edit("T1.3", ItemEdit(markers: ["hold"])) }
        }
        undoable("marker removed", done: self.item("T1.3")?.markers.isEmpty == true, undone: self.item("T1.3")?.markers == ["hold"]) { [self] in
            if let target = item("T1.3") { model.clearMarker("hold", on: target) }
        }
    }

    private func claims() {
        undoable("claim", done: self.item("T1.3")?.claimedBy == Actor.app, undone: self.item("T1.3")?.claimedBy == nil) { self.model.claim("T1.3") }
        step("in progress lists it", check(self.model.claims.map(\.id) == ["T1.3"], "not listed")) { self.model.sidebar = .inProgress }
        // A click there opens the item in place, and the button goes to it in its list
        step("a click in in progress opens it in place", check(self.model.sidebar == .inProgress
                && self.model.selectedItem == "T1.3" && self.model.selectionIsOutsideItsList, "it left the list")) { [self] in
            model.selectedItem = nil
            model.openInPlace("T1.3")
        }
        // Escape or a click on empty space brings the overview back, in every view.
        step("Escape in in progress brings the overview back", { [self] in
            escaped && model.selectedItem == nil && model.sidebar == .inProgress ? nil : "the item stayed open"
        }) { [self] in escaped = press("\u{1b}", code: 53) }
        step("Escape with nothing open passes the key on", { [self] in escaped ? "it was used" : nil }) { [self] in escaped = press("\u{1b}", code: 53) }
        for view in [SidebarEntry.ready, .needsYou, .inProgress] {
            step("open T1.3 in \(view)", check(self.model.selectedItem == "T1.3", "not open")) { [self] in
                model.sidebar = view
                model.openInPlace("T1.3")
            }
            step("a click on empty space in \(view) brings the overview back", { [self] in
                escaped && model.selectedItem == nil && model.sidebar == view ? nil : "the item stayed open"
            }) { [self] in escaped = model.showOverview() }
        }
        step("open T1.3 in in progress again", check(self.model.selectedItem == "T1.3", "not open")) { [self] in
            model.sidebar = .inProgress
            model.openInPlace("T1.3")
        }
        step("Escape is left to a text field that has focus", { [self] in
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
            window?.contentView?.addSubview(field)
            defer {
                window?.makeFirstResponder(nil)
                field.removeFromSuperview()
            }
            guard window?.makeFirstResponder(field) == true else { return "no focus" }
            return !press("\u{1b}", code: 53) && model.selectedItem == "T1.3" ? nil : "it closed the item"
        }) {}
        step("Escape is left to the editor", { [self] in
            model.editorOpen && !press("\u{1b}", code: 53) && model.selectedItem == "T1.3" ? nil : "it closed the item"
        }) { self.model.editCommand = .open }
        step("close the editor", check(!self.model.editorOpen && self.model.selectedItem == "T1.3", "not back")) { self.model.editCommand = .cancel }
        step("show in list goes to it in its project", check(self.model.sidebar == .project("T")
                && self.model.selectedItem == "T1.3" && !self.model.selectionIsOutsideItsList, "not in its list")) { self.model.showInList() }
        step("back to in progress", check(self.model.sidebar == .inProgress, "not there")) { self.model.sidebar = .inProgress }
        step("the claim leaves ready", check(!self.model.ready.reviewed.contains { $0.id == "T1.3" }, "still ready")) { self.model.sidebar = .ready }
        undoable("release", done: self.item("T1.3")?.claimedBy == nil, undone: self.item("T1.3")?.claimedBy == Actor.app) { self.model.release("T1.3") }
        step("a held claim says it cannot go on", check(self.model.store.readiness(of: "T1.2")?.state == .held, "not held")) { [self] in
            model.claim("T1.2")
            model.perform { try $0.setHold("T1.2", "wait") }
            model.sidebar = .inProgress
        }
        step("tidy", check(self.item("T1.2")?.claimedBy == nil, "still claimed")) { [self] in
            model.perform { try $0.setHold("T1.2", nil) }
            model.release("T1.2")
            model.jump(to: "T1.2")
        }
    }

    /// The owner's priority queue from the menus and the detail pane; Ready lists it first.
    private func priorityQueue() {
        let queue = { self.model.store.priorityQueue().map(\.id) }
        undoable("add to priority", done: queue() == ["T1.3"], undone: queue().isEmpty) { self.model.setQueued("T1.3", true) }
        step("a second goes to the end", check(queue() == ["T1.3", "T1.2"], "not at the end")) { self.model.setQueued("T1.2", true) }
        undoable("move up in priority", done: queue() == ["T1.2", "T1.3"], undone: queue() == ["T1.3", "T1.2"]) {
            self.model.moveInQueue("T1.2", up: true)
        }
        step("the top does not move up", check(queue() == ["T1.2", "T1.3"], "it moved")) { self.model.moveInQueue("T1.2", up: true) }
        step("move down in priority", check(queue() == ["T1.3", "T1.2"], "did not move down")) { self.model.moveInQueue("T1.2", up: false) }
        step("Ready lists the queue first", check(self.model.ready.priority.map(\.id) == ["T1.3", "T1.2"]
                && !self.model.ready.reviewed.contains { $0.id == "T1.3" }, "not first")) { self.model.sidebar = .ready }
        step("the detail pane says the place", check(self.model.queuePlace("T1.2")! == (2, 2), "wrong place")) { self.model.jump(to: "T1.2") }
        step("remove from priority", check(queue().isEmpty, "still queued")) { [self] in
            model.setQueued("T1.3", false)
            model.setQueued("T1.2", false)
        }
    }

    /// A segment filed straight under a project holds the work itself until something goes under it.
    private func leafSegments() {
        step("a segment with no children is in the ready list", { [self] in
            guard let id = emptySegment else { return "no segment made" }
            return model.ready.reviewed.contains { $0.id == id } ? nil : "\(id) is not listed"
        }) { [self] in
            model.message = nil
            try outside {
                let made = try $0.create(parent: "T", title: "Alone")
                emptySegment = made.createdID
                return made
            }
            model.sidebar = .ready
        }
        step("it can be claimed from the app", check(self.emptySegment.flatMap { self.item($0)?.claimedBy } == Actor.app, "not claimed")) { [self] in
            if let id = emptySegment { model.claim(id) }
        }
        step("released again", check(self.emptySegment.flatMap { self.item($0)?.claimedBy } == nil, "still claimed")) { [self] in
            if let id = emptySegment { model.release(id) }
        }
        step("with a child it leaves the ready list", { [self] in
            guard let id = emptySegment else { return "no segment made" }
            return model.ready.reviewed.contains { $0.id == id } ? "\(id) is still listed" : nil
        }) { [self] in
            if let id = emptySegment { try outside { try $0.create(parent: id, title: "Below") } }
        }
    }

    /// The order and the strip are what the pane draws from, so these read what is on the screen.
    private func detailPane() {
        step("the body is first in the pane", check(DetailSection.allCases.prefix(2) == [.text, .strip], "the order changed")) { self.model.jump(to: "T1.3") }
        step("the strip has no rank, project or size", { [self] in
            guard let target = item("T1.3") else { return "no item" }
            let names = Set(model.store.detailStrip(of: target).facts.map(\.name))
            return names.isDisjoint(with: ["Rank", "Project", "Size"]) && names.isSuperset(of: ["Kind", "Status", "Ready"]) ? nil : "\(names.sorted())"
        }) {}
        step("empty fields are hidden", { [self] in
            guard let target = item("T1.3") else { return "no item" }
            return model.store.shownFields(of: target, wanted: model.wantedFields).isEmpty ? nil : "something is shown"
        }) {}
        step("Add shows the field it names", { [self] in
            guard let target = item("T1.3") else { return "no item" }
            return model.store.shownFields(of: target, wanted: model.wantedFields) == [.hold] ? nil : "not shown"
        }) { self.model.wantedFields.insert(.hold) }
        step("another item starts with its empty fields hidden", check(self.model.wantedFields.isEmpty, "still wanted")) { self.model.jump(to: "T1.2") }
        step("back, for the question", noMessage) { [self] in
            model.jump(to: "T1.3")
            model.perform { try $0.setOwnerDecision("T1.3", "Which of the two?", options: SelfTest.pair) }
        }
        step("an item's own question shows once", { [self] in
            guard let target = item("T1.3") else { return "no item" }
            let strip = model.store.detailStrip(of: target)
            let said = strip.lines + strip.facts.map(\.value)
            guard !said.contains(where: { $0.contains("Which of the two?") }) else { return "said in the strip too" }
            return model.store.shownFields(of: target, wanted: []) == [.ownerDecision] ? nil : "the field is not shown"
        }) {}
        step("tidy the question", check(self.item("T1.3")?.ownerDecision == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", nil) }
            model.jump(to: "T1.2")
        }
    }

    private func flatRows() {
        step("a row at rest has no ground", check(RowGround.pick(selected: false, hovered: false) == .none, "it has one")) {}
        step("the pointer gives a row a ground", check(RowGround.pick(selected: false, hovered: true) == .hover, "no ground")) {}
        step("the selection beats the pointer", check(RowGround.pick(selected: true, hovered: true) == .selected, "wrong ground")) {}
        step("a row's pitch is about 26 pt", { [self] in
            guard let height = model.rowHeight else { return "no row drew" }
            let pitch = height + FlatRow.spacing
            return (24...27).contains(pitch) ? nil : "pitch \(pitch)"
        }) { self.model.jump(to: "T1.2") }
    }

    /// What is in the plan folder, by path and size.
    private func folderPrint() -> [String] {
        let walker = FileManager.default.enumerator(at: plan, includingPropertiesForKeys: [.fileSizeKey])
        return (walker?.allObjects as? [URL] ?? []).map { url in
            "\(url.path) \((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)"
        }.sorted()
    }

    private func overviewPane() {
        let start = Date()
        step("an item selected, the overview is not up", check(self.model.overviewUpSince == nil, "it is up")) { [self] in
            model.clock = { start }
            model.jump(to: "T1.2")
            model.overviewSeen = false
            model.overviewDrawn = false
        }
        step("nothing selected shows the overview", check(self.model.overviewDrawn && self.model.overviewUpSince == start, "the pane is not up")) { self.model.selectedItem = nil }
        step("4 seconds then an item selected, quitting leaves the look", check(self.model.lookOnLeaving(now: "now") == nil, "the look moved")) { [self] in
            model.clock = { start.addingTimeInterval(4) }
            model.jump(to: "T1.2")
        }
        step("a new stretch starts from nothing", check(self.model.lookOnLeaving(now: "now") == nil, "the first stretch counted")) { [self] in
            model.selectedItem = nil
            model.clock = { start.addingTimeInterval(8) }
        }
        step("5 seconds, quitting moves the look", check(self.model.lookOnLeaving(now: "now") == "now", "the look stayed")) { [self] in
            model.clock = { start.addingTimeInterval(9) }
        }
        step("it still counts once an item is selected", check(self.model.lookOnLeaving(now: "now") == "now", "the look stayed")) { self.model.jump(to: "T1.2") }
        step("back to the overview, on the real clock", noMessage) { [self] in
            model.clock = { Date() }
            model.selectedItem = nil
        }
        step("seen, nothing is listed", check(self.model.overview.changes.isEmpty && self.model.lastLook != nil, "changes are listed")) { [self] in
            // The log counts in seconds, and a change in the second of the look stays listed.
            Thread.sleep(forTimeInterval: 1.1)
            model.markSeen()
        }
        step("the last look writes nothing to the plan", { [self] in
            let before = folderPrint()
            model.markSeen()
            return folderPrint() == before ? nil : "the plan folder changed"
        }) {}
        step("the owner's own change is not news", check(self.model.overview.changes.isEmpty, "it is listed")) { [self] in
            model.perform { try $0.setHold("T1.3", "own") }
        }
        step("another's change is listed", check(self.model.overview.changes.map(\.id) == ["T1.3"], "not listed")) { [self] in
            model.perform { try $0.setHold("T1.3", nil) }
            try outside { try $0.edit("T1.3", ItemEdit(title: "Gamma news")) }
        }
        step("a question is in what waits on you", check(self.model.requests.contains { $0.item.id == "T1.2" }, "not listed")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.2", "Which?", options: SelfTest.pair) }
        }
        step("tidy the overview", check(self.item("T1.3")?.title == "Gamma", "the title is not back")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.2", nil) }
            try outside { try $0.edit("T1.3", ItemEdit(title: "Gamma")) }
            model.jump(to: "T1.2")
        }
        step("overview never shown, quitting leaves the look", { [self] in
            model.lookOnLeaving(now: "now") == nil ? nil : "the look moved"
        }) { [self] in
            // Opened and an item selected before anything draws, as with an item open the whole time.
            model.open(plan, remember: false)
            model.jump(to: "T1.2")
        }
    }

    /// A key press made here and handed to the real handler. It is posted nowhere.
    private func press(_ key: String, code: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [], in target: NSWindow? = nil, isKey: Bool = true) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code) else { return false }
        return KeyMonitor.handle(event, in: target ?? model.planWindow, isKey: isKey, model: model)
    }

    private var window: NSWindow? { model.planWindow }

    /// What the last Escape or click on empty space returned, for its check.
    private var escaped = false

    /// Reports a sheet without showing one: AppKit would pull a real sheet onto a screen.
    private final class SheetedWindow: NSWindow {
        override var attachedSheet: NSWindow? { self }
    }

    /// The window's search field, found as AppKit has it: in the toolbar here, in the plan's own bar in another app.
    private func searchField(in window: NSWindow) -> NSTextField? {
        func find(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.placeholderString == "ID, title or text" { return field }
            for child in view.subviews {
                if let found = find(child) { return found }
            }
            return nil
        }
        return (window.contentView?.superview ?? window.contentView).flatMap(find)
    }

    /// A place in the plan's part of the window where a press lands on no text field.
    private func placeOffAnyField(in window: NSWindow) -> NSPoint? {
        guard let (_, frame) = PlanEvents.area(model) else { return nil }
        for across in [0.5, 0.35, 0.65, 0.2, 0.8] {
            for up in [0.5, 0.3, 0.7, 0.15, 0.85] {
                let point = NSPoint(x: frame.minX + frame.width * across, y: frame.minY + frame.height * up)
                if !KeyMonitor.isTextField(KeyMonitor.hit(point, in: window)) { return point }
            }
        }
        return nil
    }

    /// A press in the plan on no field takes the keys from the field that had them, so the next letter
    /// is the plan's. The press is handed to the real handler, as the keys are; it is posted nowhere.
    private func clicks() {
        step("with the keys in the search field a letter is the field's", { [self] in press("d") ? "the plan took a letter typed into a field" : nil }) { [self] in
            model.message = nil
            model.jump(to: "T1.3")
            guard let window, let field = searchField(in: window) else { throw SelfTestProblem("the window has no search field") }
            window.makeFirstResponder(field)
            if !(window.firstResponder is NSText) { throw SelfTestProblem("the search field did not take the keys") }
        }
        step("a press on the field leaves the keys with it", { [self] in
            window?.firstResponder is NSText ? nil : "the keys left the field"
        }) { [self] in
            guard let window, let field = searchField(in: window) else { throw SelfTestProblem("the window has no search field") }
            let middle = field.convert(NSPoint(x: field.bounds.midX, y: field.bounds.midY), to: nil)
            if KeyMonitor.pressed(at: middle, in: window, model: model) { throw SelfTestProblem("a press on a field took the keys from it") }
        }
        step("a press in the plan on no field takes the keys, and the next letter is the plan's", { [self] in
            if window?.firstResponder is NSText { return "the field still has the keys" }
            return press("d") && item("T1.3")?.status == .done ? nil : "the letter after the press did not reach the plan"
        }) { [self] in
            guard let window, let place = placeOffAnyField(in: window) else { throw SelfTestProblem("no place in the plan without a field") }
            if !KeyMonitor.pressed(at: place, in: window, model: model) { throw SelfTestProblem("the press did not take the keys") }
        }
        step("and back", check(self.item("T1.3")?.status == .open && self.model.selectedItem == "T1.2", "not put back")) { [self] in
            model.undo()
            model.message = nil
            model.jump(to: "T1.2")
        }
    }

    private func keys() {
        for (key, title) in [("1", "Ready"), ("2", "In Progress"), ("3", "Needs You"), ("f", "Search"), ("k", "Command Menu")] {
            step("Cmd-\(key) is \(title) in the Go menu", { [self] in
                let item = NSApp.mainMenu?.item(withTitle: "Go")?.submenu?.item(withTitle: title)
                return item?.keyEquivalent == key && item?.keyEquivalentModifierMask == .command ? nil : "not bound"
            }) {}
        }
        step("a key with nothing selected does nothing", { [self] in press("d") ? "it was used" : nil }) { [self] in
            model.selectedItem = nil
        }
        step("D sets done on the selected row", check(self.item("T1.3")?.status == .done, "not done")) { [self] in
            model.jump(to: "T1.3")
            _ = press("d")
        }
        step("the key says what it did", check(self.model.notice == "T1.3 set to done. Cmd-Z undoes.", "no line")) {}
        step("Cmd-Z's undo restores the status and clears the line", check(self.item("T1.3")?.status == .open && self.model.notice == nil, "not restored")) { self.model.undo() }
        step("the next action clears the line", check(self.model.notice == nil, "still shown")) { [self] in
            _ = press("d")
            guard model.notice != nil else { throw StoreError("no line") }
            model.perform { try $0.setReviewed("T1.3", true) }
        }
        step("O sets it open again", check(self.item("T1.3")?.status == .open, "not open")) { _ = self.press("o") }
        step("a key in another window does nothing", { [self] in
            let other = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: true)
            return !press("d", in: other) && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("a key while the plan window is not key does nothing", { [self] in
            !press("d", isKey: false) && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("a key with a sheet attached does nothing", { [self] in
            let real = model.planWindow
            defer { model.planWindow = real }
            let sheeted = SheetedWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [], backing: .buffered, defer: true)
            model.planWindow = sheeted
            return !press("d", in: sheeted) && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("K asks for the note a kill needs", check(self.model.prompt != nil && self.item("T1.3")?.status == .open, "no prompt")) { _ = self.press("k") }
        step("a key does nothing under a sheet", { [self] in
            !press("d") && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("close the sheet", noMessage) { self.model.prompt = nil }
        step("a key with Cmd or Shift held is left alone", { [self] in
            !press("d", modifiers: .command) && !press("d", modifiers: .shift) && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("a key is left alone while a text field has focus", { [self] in
            let field = NSTextView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
            window?.contentView?.addSubview(field)
            defer {
                window?.makeFirstResponder(nil)
                field.removeFromSuperview()
            }
            guard window?.makeFirstResponder(field) == true, window?.firstResponder === field else { return "no focus" }
            return !press("d") && item("T1.3")?.status == .open ? nil : "it fired"
        }) {}
        step("a key is left alone while the editor is open", { [self] in
            !press("d") && item("T1.3")?.status == .open ? nil : "it fired"
        }) { self.model.editCommand = .open }
        step("close the editor", check(!self.model.editorOpen, "still open")) { self.model.editCommand = .cancel }
        step("the command menu opens with the actions", check(self.model.paletteDrawn && self.model.paletteEntries.contains { $0.target == .action("needsYou") }, "not drawn")) { [self] in
            model.paletteDrawn = false
            model.openPalette()
        }
        step("a letter stays in the menu's field", { [self] in !press("d") && item("T1.3")?.status == .open ? nil : "it fired" }) {}
        step("the arrows move the mark", check(self.model.paletteIndex == 1, "it did not move")) { _ = self.press("", code: 125) }
        step("and wrap", check(self.model.paletteIndex == 0, "it did not come back")) { _ = self.press("", code: 126) }
        step("Esc closes it", check(!self.model.paletteOpen, "still open")) { _ = self.press("", code: 53) }
        step("Return runs an action", check(self.model.sidebar == .needsYou && !self.model.paletteOpen, "it did not run")) { [self] in
            model.openPalette()
            model.paletteQuery = "needs you"
            _ = press("", code: 36)
        }
        step("the menu goes to an item by ID", check(self.model.selectedItem == "T1.2", "wrong item")) { [self] in
            model.openPalette()
            model.paletteQuery = "T1.2"
            model.runPalette()
        }
        step("the menu sets a status", check(self.item("T1.2")?.status == .done, "not done")) { [self] in
            model.openPalette()
            model.paletteQuery = "status done"
            model.runPalette()
        }
        step("put it back", check(self.item("T1.2")?.status == .open, "not open")) { _ = self.press("o") }
        step("search covers the body", check(self.model.rows.map(\.id).contains("T1.2"), "not found")) { [self] in
            try outside { try $0.edit("T1.2", ItemEdit(body: "the word zebrafish\n")) }
            model.query = "zebrafish"
        }
        step("the menu finds the body too", check(self.model.paletteEntries.contains { $0.target == .item("T1.2") }, "not found")) { [self] in
            model.query = ""
            model.openPalette()
            model.paletteQuery = "zebrafish"
        }
        step("tidy the keys", check(self.model.selectedItem == "T1.2" && !self.model.paletteOpen, "not back")) { [self] in
            model.closePalette()
            model.jump(to: "T1.2")
        }
    }

    private func decisionQueue() {
        step("a question with two answers", check(self.item("T1.3")?.ownerOptions == SelfTest.pair, "no answers")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", "Keep it, or not?", options: SelfTest.pair) }
            model.sidebar = .needsYou
        }
        step("it sits in its segment's group", check(self.model.decisions.first { $0.id == "T1" }?.entries.contains { $0.request.item.id == "T1.3" } == true, "not grouped")) {}
        step("the item that unblocks more comes first, ahead of the plan's order", { [self] in
            let order = model.decisions.first { $0.id == "T1" }?.entries.map(\.request.item.id) ?? []
            return order == ["T1.3", "T1.1"] ? nil : "the order is \(order)"
        }) { [self] in
            model.perform { try $0.setOwnerDecision("T1.1", "Which?", options: SelfTest.pair) }
            model.perform { try $0.link("T1.1", .blockedBy, "T1.3") }
        }
        step("clear the second question", check(self.item("T1.1")?.ownerDecision == nil && self.item("T1.1")?.blockedBy.isEmpty == true, "still set")) { [self] in
            model.perform { try $0.unlink("T1.1", .blockedBy, "T1.3") }
            model.perform { try $0.setOwnerDecision("T1.1", nil) }
        }
        undoable("an answer button", done: self.item("T1.3")?.ownerDecision == nil && self.item("T1.3")?.body.contains("Keep it (asked") == true,
                 undone: self.item("T1.3")?.ownerDecision != nil && self.item("T1.3")?.ownerOptions.count == 2) { [self] in
            model.perform { try $0.answerDecision("T1.3", "Keep it") }
        }
        step("undo it for the free text", check(self.item("T1.3")?.ownerDecision != nil, "not back")) { self.model.undo() }
        step("Answer... asks", check(self.model.prompt != nil, "no prompt")) { self.model.prompt = .answer(id: "T1.3") }
        step("a free-text answer takes", check(self.item("T1.3")?.body.contains("Neither (asked") == true && self.item("T1.3")?.ownerDecision == nil, "not answered")) { [self] in
            model.prompt = nil
            model.answer(.answer(id: "T1.3"), with: "Neither")
        }
        step("put the item back", check(self.item("T1.3")?.ownerDecision == nil && self.item("T1.3")?.body.isEmpty == true, "not back")) { [self] in
            model.undo()
            model.perform { try $0.setOwnerDecision("T1.3", nil) }
            model.jump(to: "T1.2")
        }
    }

    private func picklist() {
        step("a question with no answers is refused in the pane", { [self] in
            model.message?.contains("two to four options") == true && item("T1.3")?.ownerDecision == nil ? nil : "not refused: \(model.message ?? "nil")"
        }) { [self] in
            model.jump(to: "T1.3")
            model.saveDecision("T1.3", question: "Which?", labels: ["Only one", "", "", ""], whys: ["", "", "", ""])
        }
        step("with two it is saved", check(self.item("T1.3")?.ownerOptions.count == 2, "not saved")) { [self] in
            model.message = nil
            model.saveDecision("T1.3", question: "Which?", labels: ["Keep it", "Drop it", "", ""], whys: ["it costs nothing", "", "", ""])
        }
        step("the first answer is marked recommended, with its why", { [self] in
            let rows = item("T1.3")?.picklist ?? []
            return rows.map(\.recommended) == [true, false] && rows.first?.why == "it costs nothing" ? nil : "\(rows)"
        }) {}
        step("Discuss asks", check(self.model.prompt != nil, "no prompt")) { self.model.prompt = .discuss(id: "T1.3") }
        undoable("Discuss with a comment", done: self.item("T1.3")?.discussion?.comment == "neither of these",
                 undone: self.item("T1.3")?.ownerDiscuss == nil && self.item("T1.3")?.ownerDecision != nil) { [self] in
            model.prompt = nil
            model.answer(.discuss(id: "T1.3"), with: "neither of these")
        }
        step("it keeps the question and its answers", check(self.item("T1.3")?.ownerDecision == "Which?" && self.item("T1.3")?.ownerOptions.count == 2, "lost them")) {}
        step("it moves to the group at the end", { [self] in
            let last = model.decisions.last
            return last?.title == "You asked to discuss" && last?.entries.map(\.request.item.id) == ["T1.3"] ? nil : "last is \(last?.title ?? "nil")"
        }) { self.model.sidebar = .needsYou }
        step("it is not counted as owed", check(!self.model.requests.contains { $0.item.id == "T1.3" }, "still counted")) {}
        step("new answers clear it", check(self.item("T1.3")?.ownerDiscuss == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerOptions("T1.3", [OwnerOption("Yes"), OwnerOption("No")]) }
        }
        step("Discuss with no comment", check(self.item("T1.3")?.ownerDiscuss != nil && self.item("T1.3")?.discussion?.comment == nil, "not set")) { [self] in
            model.answer(.discuss(id: "T1.3"), with: "")
        }
        step("clear the question", check(self.item("T1.3")?.ownerDecision == nil && self.item("T1.3")?.ownerDiscuss == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", nil) }
        }
        step("a question from before the rule says so", { [self] in
            guard item("T1.3")?.lacksOptions == true else { return "not marked" }
            return model.store.check().warnings.contains("T1.3: owner_decision has no options yet") ? nil : "no warning"
        }) { [self] in
            try write(String(decoding: try item("T1.3").map { var old = $0; old.ownerDecision = "Filed before the rule?"; return try old.rendered() } ?? [], as: UTF8.self), to: "items/T/T1.3.md")
            model.reloadFromDisk()
        }
        step("put it back", check(self.item("T1.3")?.ownerDecision == nil, "still set")) { [self] in
            model.perform { try $0.setOwnerDecision("T1.3", nil) }
            model.jump(to: "T1.2")
        }
    }

    /// An owner action has its own two answers: Done, and Problem with what went wrong.
    /// A picture attached through the model shows as a picture block, opens full size in a window of
    /// its own (Esc closes it), and undo takes the file and the line back out together.
    private func pictures() {
        // a one-pixel PNG
        let png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01,
                            0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41,
                            0x54, 0x78, 0x9C, 0x63, 0xF8, 0x0F, 0x00, 0x01, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49,
                            0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        undoable("attach a picture", done: self.item("T1.2")?.pictures.first?.caption == "One dot" && self.pictureFile() != nil,
                 undone: self.item("T1.2")?.pictures.isEmpty == true && self.pictureFile() == nil) { [self] in
            model.message = nil
            model.perform { try $0.attachPicture("T1.2", bytes: png, caption: "One dot") }
            model.jump(to: "T1.2")
        }
        step("its line is a picture block in the description", check(
            self.item("T1.2").map { BodyDisplay.blocks(of: $0).contains { $0.style == .picture && $0.picture?.caption == "One dot" } } == true,
            "no picture block")) {}
        step("the picture's file is found from its line", check(
            self.item("T1.2")?.pictures.first.flatMap { self.model.pictureURL($0) }.map { FileManager.default.fileExists(atPath: $0.path) } == true,
            "not found")) {}
        step("a click opens it full size in a window of its own", check(NSApp.windows.contains { $0.title == "One dot" && $0.isVisible }, "no window")) { [self] in
            if let url = item("T1.2")?.pictures.first.flatMap({ model.pictureURL($0) }) { PictureWindow.show(url, caption: "One dot") }
        }
        step("Esc closes it", check(!NSApp.windows.contains { $0.title == "One dot" && $0.isVisible }, "still open")) {
            NSApp.windows.first { $0.title == "One dot" }?.cancelOperation(nil)
        }
        step("undo it for the steps after", check(self.item("T1.2")?.pictures.isEmpty == true, "still there")) { self.model.undo() }
    }

    /// The picture file attached to T1.2, if it is on disk.
    private func pictureFile() -> URL? {
        let folder = plan.appendingPathComponent("items/T/T1.2")
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasSuffix(".png") }
        return names.first.map { folder.appendingPathComponent($0) }
    }

    private func ownerActions() {
        step("an owner action is in Needs you as an action", { [self] in
            model.requests.contains { $0.item.id == "T1.3" && $0.kind == .action } ? nil : "not listed"
        }) { [self] in
            model.message = nil
            model.perform { try $0.setOwnerAction("T1.3", "Look at the header") }
            model.sidebar = .needsYou
        }
        undoable("Done on an owner action", done: self.item("T1.3")?.status == .done && self.item("T1.3")?.body.contains("Owner confirmed") == true,
                 undone: self.item("T1.3")?.status == .open && self.item("T1.3")?.ownerAction == "Look at the header") { [self] in
            model.perform { try $0.confirmAction("T1.3") }
        }
        step("done, it leaves Needs you", check(!self.model.requests.contains { $0.item.id == "T1.3" }, "still listed")) {}
        step("put the action back", check(self.item("T1.3")?.ownerAction != nil && self.item("T1.3")?.status == .open, "not back")) { self.model.undo() }
        step("Problem... asks", check(self.model.prompt != nil, "no prompt")) { self.model.prompt = .problem(id: "T1.3") }
        step("a problem with no words is refused", { [self] in
            model.message?.contains("what went wrong") == true && item("T1.3")?.ownerAction != nil && item("T1.3")?.ownerProblem == nil ? nil : "not refused: \(model.message ?? "nil")"
        }) { [self] in
            model.prompt = nil
            model.answer(.problem(id: "T1.3"), with: "  ")
        }
        undoable("Problem with what went wrong", done: self.item("T1.3")?.problem?.comment == "the header is still pale" && self.item("T1.3")?.ownerAction == nil,
                 undone: self.item("T1.3")?.ownerProblem == nil && self.item("T1.3")?.ownerAction == "Look at the header") { [self] in
            model.message = nil
            model.answer(.problem(id: "T1.3"), with: "the header is still pale")
        }
        step("after a problem the item is back with the agents", { [self] in
            guard item("T1.3")?.status == .open, !model.requests.contains(where: { $0.item.id == "T1.3" }) else { return "still with the owner" }
            guard model.store.readiness(of: "T1.3")?.isReady == true else { return "not ready" }
            return model.store.ownerProblems().map(\.id) == ["T1.3"] ? nil : "not in the coordinator's list"
        }) {}
        step("asking again clears the problem", check(self.item("T1.3")?.ownerProblem == nil && self.item("T1.3")?.ownerAction != nil, "still marked")) { [self] in
            model.perform { try $0.setOwnerAction("T1.3", "Look again") }
        }
        step("put the item back", check(self.item("T1.3")?.ownerAction == nil && self.item("T1.3")?.body.contains("Owner") == true, "not cleared")) { [self] in
            model.perform { try $0.setOwnerAction("T1.3", nil) }
        }
        step("and its text", check(self.item("T1.3")?.body.isEmpty == true, "text not back")) { [self] in
            model.perform { try $0.edit("T1.3", ItemEdit(body: "")) }
            model.jump(to: "T1.2")
        }
    }

    private func editing() {
        step("edit opens", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("type what cancel will drop", noMessage) { self.model.editCommand = .setTitle("Not kept") }
        step("edit and cancel closes and writes nothing", check(!self.model.editorOpen && self.item("T1.2")?.title == "Beta", "cancel did not close, or wrote")) { self.model.editCommand = .cancel }
        step("edit again", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("type", noMessage) { [self] in model.editCommand = .setTitle("Beta two") }
        step("type a body with awkward text", noMessage) { [self] in model.editCommand = .setBody("---\ntitle: not front matter\n\ttab, emoji \u{1F389}, \"quotes\"\n") }
        step("save closes and writes", check(!self.model.editorOpen && self.item("T1.2")?.title == "Beta two", "save did not take")) { self.model.editCommand = .save }
        step("the body came back byte for byte", check(self.item("T1.2")?.body == "---\ntitle: not front matter\n\ttab, emoji \u{1F389}, \"quotes\"\n", "the body changed")) {}
        step("save, undo", check(self.item("T1.2")?.title == "Beta", "undo did not restore it")) { self.model.undo() }
        step("save, redo", check(self.item("T1.2")?.title == "Beta two", "redo did not repeat it")) { self.model.redo() }
        step("edit, for a bad size", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("type a bad size", noMessage) { self.model.editCommand = .setSize("huge") }
        step("a refused save keeps the editor and the text", { [self] in
            guard model.message?.contains("bad size") == true else { return "no refusal: \(model.message ?? "nil")" }
            return model.editorOpen ? nil : "the editor closed"
        }) { self.model.editCommand = .save }
        step("cancel the refused edit", check(!self.model.editorOpen, "the editor stayed open")) { [self] in
            model.message = nil
            model.editCommand = .cancel
        }
        step("an edit survives going to another item and back: open", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("an edit survives: type", noMessage) { self.model.editCommand = .setTitle("Unsaved words") }
        step("an edit survives: leave", check(self.model.hasDraft("T1.2"), "no unsaved mark")) { self.model.selectedItem = "T1.3" }
        step("an edit survives: come back", check(self.model.editorOpen, "the unsaved edit is gone")) { self.model.selectedItem = "T1.2" }
        step("an edit survives: cancel", check(!self.model.editorOpen && !self.model.hasDraft("T1.2"), "the edit is still open")) { self.model.editCommand = .cancel }
        step("reviewed off and on", check(self.item("T1.2")?.reviewed == false, "still reviewed")) { [self] in
            model.perform { try $0.setReviewed("T1.2", false) }
        }
        step("reviewed, undo", check(self.item("T1.2")?.reviewed == true, "undo did not restore it")) { self.model.undo() }
    }

    private func moving() {
        undoable("move across projects", done: self.item("T1.3")?.project == "U", undone: self.item("T1.3")?.project == "T") { [self] in
            model.answer(.moveTo(id: "T1.3"), with: "U1")
        }
        step("move it back", check(self.item("T1.3")?.project == "T", "not back")) { [self] in
            model.answer(.moveTo(id: "T1.3"), with: "T1")
        }
        step("a move under itself is refused", refused("inside")) { self.model.answer(.moveTo(id: "T1.1"), with: "T1.1.1") }
        step("clear", noMessage) { [self] in
            model.message = nil
            model.jump(to: "T1.2")
        }
        undoable("reorder up", done: self.model.store.children(of: "T1").first?.id == "T1.2", undone: self.model.store.children(of: "T1").first?.id == "T1.1") { self.model.moveSelected(by: -1) }
        step("reorder at the top does nothing", check(self.model.store.children(of: "T1").first?.id == "T1.2", "it moved")) { self.model.moveSelected(by: -1) }
        step("reorder down", check(self.model.store.children(of: "T1").first?.id == "T1.1", "it did not move")) { self.model.moveSelected(by: 1) }
        undoable("drop into", done: self.item("U1.1")?.parent == "T1", undone: self.item("U1.1")?.parent == "U1") { [self] in
            model.drop("U1.1", on: "T1", zone: .into, payload: "U1.1")
        }
        step("drop back", check(self.item("U1.1")?.parent == "U1", "not back")) { self.model.drop("U1.1", on: "U1", zone: .into, payload: "U1.1") }
        step("a drop on itself does nothing", check(self.item("T1.1")?.parent == "T1", "it moved")) { self.model.drop("T1.1", on: "T1.1", zone: .into, payload: "T1.1") }
        step("a card's own drag moves it, through the same provider a drag makes", check(self.item("T1.1.1")?.parent == "T1.3", "the drag did not land")) { [self] in
            model.dragging = "T1.1.1"
            readPayload(of: NSItemProvider(object: "T1.1.1" as NSString)) { self.model.drop("T1.1.1", on: "T1.3", zone: .into, payload: $0) }
        }
        step("put the dragged card back", check(self.item("T1.1.1")?.parent == "T1.1", "not back")) { self.model.undo() }
        step("a text drag from another app moves nothing", check(self.item("T1.1.1")?.parent == "T1.1", "a stale drag moved T1.1.1")) { [self] in
            model.dragging = "T1.1.1"
            model.drop("T1.1.1", on: "T1.3", zone: .into, payload: "words from a browser")
        }
    }

    private func links() {
        undoable("link added", done: self.item("T1.2")?.blockedBy == ["T1.3"], undone: self.item("T1.2")?.blockedBy.isEmpty == true) { [self] in
            model.perform { try $0.link("T1.2", .blockedBy, "T1.3") }
        }
        undoable("link removed", done: self.item("T1.2")?.blockedBy.isEmpty == true, undone: self.item("T1.2")?.blockedBy == ["T1.3"]) { [self] in
            model.perform { try $0.unlink("T1.2", .blockedBy, "T1.3") }
        }
        step("a link to nothing is refused", refused("no item")) { [self] in
            model.perform { try $0.link("T1.2", .related, "Z9") }
        }
        step("clear", noMessage) { self.model.message = nil }
    }

    private func lists() {
        step("search", check(self.model.rows.map(\.id) == ["T1.1"], "wrong rows: \(self.model.rows.map(\.id))")) { self.model.query = "alpha" }
        step("search with no match", check(self.model.rows.isEmpty, "rows found")) { self.model.query = "no such thing" }
        step("search a selection", noMessage) { [self] in
            model.query = "delta"
            model.selectedItem = "U1.1"
        }
        step("search ends", check(!self.model.isSearching, "still searching")) { self.model.query = "" }
        for entry in [SidebarEntry.ready, .inProgress, .needsYou, .project("T"), .project("U")] {
            step("sidebar: \(entry)", noMessage) { self.model.sidebar = entry }
        }
        step("add a note from outside", check(self.model.store.notes.count == 1, "no note")) { [self] in
            try write("---\ntitle: A note\n---\nThe text.\n", to: "notes/01-a-note.md")
            model.reloadFromDisk()
        }
        step("sidebar: note", check(self.model.selectedNote != nil, "no note selected")) { self.model.sidebar = .note("01-a-note") }
        step("a shut Notes section still lists the open note", check(self.model.sidebarNotes.count == 1 && self.model.selectedNote != nil, "wrong notes listed")) { self.model.notesOpen = false }
        step("shut, it lists nothing else", check(self.model.sidebarNotes.isEmpty, "notes are listed")) { self.model.sidebar = .ready }
        step("open, it lists them all", check(self.model.sidebarNotes.count == self.model.store.notes.count && !self.model.sidebarNotes.isEmpty, "not all listed")) { self.model.notesOpen = true }
        step("a run with no person does not remember it", { UserDefaults.standard.object(forKey: "notesOpen") == nil ? nil : "it was stored" }) {}
        step("the foot of the sidebar names the plan, and the path waits for hover", { [self] in
            guard model.footerName == model.store.name else { return "the name is \(model.footerName)" }
            return model.footerPath.hasSuffix("plan") ? nil : "the path is \(model.footerPath)"
        }) { self.model.sidebar = .note("01-a-note") }
        // A note's title and text are edited, and the note retired, from the app, each undoable
        undoable("edit a note", done: self.model.store.notes.first?.title == "A better note"
                    && self.model.store.notes.first?.body.contains("New text.") == true,
                 undone: self.model.store.notes.first?.title == "A note") { [self] in
            if let base = model.store.notes.first { model.saveNote(base.name, title: "A better note", body: "New text.\n", base: base) }
        }
        step("a note changed on disk while editing is refused", refused("changed on disk")) { [self] in
            guard var stale = model.store.notes.first else { return }
            stale.title = "What the editor opened"
            model.saveNote(stale.name, title: "Overwritten", body: "x", base: stale)
        }
        step("and not overwritten", { [self] in
            model.store.notes.first?.title == "A better note" ? nil : "it was overwritten"
        }) { self.model.message = nil }
        undoable("retire a note", done: self.model.store.notes.isEmpty
                    && FileManager.default.fileExists(atPath: self.plan.appendingPathComponent("notes/retired/01-a-note.md").path),
                 undone: self.model.store.notes.count == 1) { self.model.retireNote("01-a-note") }
        step("bring the note back", check(self.model.store.notes.count == 1, "not back")) { [self] in
            model.message = nil
            model.undo()
            model.sidebar = .note("01-a-note")
        }
        step("a note deleted from outside", check(self.model.selectedNote == nil, "the note is still selected")) { [self] in
            try FileManager.default.removeItem(at: plan.appendingPathComponent("notes/01-a-note.md"))
            model.reloadFromDisk()
        }
        step("sidebar: none", noMessage) { self.model.sidebar = nil }
        step("the completed mirror", noMessage) { self.model.sidebar = .completed("T") }
        step("back to the list", noMessage) { self.model.sidebar = .project("T") }
        step("the window still draws off every screen", { [self] in
            let path = root.appendingPathComponent("drawn.png").path
            let kept = ProcessInfo.processInfo.arguments.firstIndex(of: "--selftest-picture").map { ProcessInfo.processInfo.arguments[$0 + 1] }
            guard Shot.write(kept ?? path, of: NSApp.windows.first { $0.isVisible }) else { return "no picture" }
            let size = (try? FileManager.default.attributesOfItem(atPath: kept ?? path)[.size] as? Int) ?? 0
            return size > 50_000 ? nil : "the picture is nearly empty: \(size) bytes"
        }) {}
        step("expand everything", noMessage) { [self] in
            model.expanded = Set(model.store.items.map(\.id))
        }
    }

    private func counters() {
        var top = ""
        var children: [String] = []
        step("a header with items below it", check(children.count == 3, "not made")) { [self] in
            model.sidebar = .project("T")
            model.answer(.newItem(parent: "T"), with: "Counted")
            top = model.selectedItem ?? ""
            for title in ["One", "Two", "Three"] {
                model.answer(.newItem(parent: top), with: title)
                children.append(model.selectedItem ?? "")
            }
            model.answer(.newItem(parent: children[0]), with: "Deeper")
            model.sidebar = .project("T")
        }
        step("the counter is every open item below", { [self] in
            model.counterText(top) == "4" ? nil : "got \(model.counterText(top) ?? "nil")"
        }) {}
        step("the tooltip says how they split", { [self] in
            model.counterHelp(top) == "4 open of 4 items below this one (3 directly)" ? nil : "got \(model.counterHelp(top) ?? "nil")"
        }) {}
        step("a card with nothing below has none", { [self] in
            model.counterText(children[1]) == nil ? nil : "got \(model.counterText(children[1]) ?? "")"
        }) {}
        // The completed mirror replaced Show closed; there a header counts what is closed
        step("nothing closed: the header is not in the mirror", { [self] in
            !model.rows.contains { $0.id == top } ? nil : "it is listed"
        }) { self.model.sidebar = .completed("T") }
        step("in the mirror a header counts the closed below it", { [self] in
            model.counterText(top) == "1" ? nil : "got \(model.counterText(top) ?? "nil")"
        }) { [self] in
            model.perform { try $0.setStatus(children[1], .done) }
        }
        step("the mirror shows the closed child and the open header above it", { [self] in
            let ids = model.rows.map(\.id)
            guard ids.contains(top), ids.contains(children[1]) else { return "rows \(ids)" }
            return ids.contains(children[0]) || ids.contains(children[2]) ? "an open sibling is listed: \(ids)" : nil
        }) { self.model.expanded.insert(top) }
        step("a jump to a closed item goes to the mirror", check(self.model.sidebar == .completed("T")
                && self.model.selectedItem == children[1], "not in the mirror")) { [self] in
            model.sidebar = .project("T")
            model.jump(to: children[1])
        }
        // The mirror is a closed item's own list, so it offers no Show in List
        step("a closed item in the mirror is in its list", check(!self.model.selectionIsOutsideItsList,
                "Show in List would lead back to the mirror")) {}
        step("in the list the header reads the open number", { [self] in
            model.counterText(top) == "3" ? nil : "got \(model.counterText(top) ?? "nil")"
        }) { [self] in
            model.expanded.remove(top)
            model.sidebar = .project("T")
        }
        step("a header with everything closed shows zero", { [self] in
            model.counterText(top) == "0" ? nil : "got \(model.counterText(top) ?? "nil")"
        }) { [self] in
            for id in [children[0] + ".1", children[0], children[2]] { model.perform { try $0.setStatus(id, .done) } }
        }
        step("drawn with the header expanded", noMessage) { [self] in
            model.expanded.insert(top)
            model.sidebar = .completed("T")
        }
        step("put the plan back", check(self.item(top)?.parent == "T", "the header went")) { [self] in
            model.sidebar = .project("T")
            model.perform { try $0.setStatus(top, .done) }
            model.expanded.remove(top)
        }
    }

    private func unsavedEdits() {
        var asked: [UnsavedQuestion] = []
        var answer = UnsavedAnswer.cancel
        step("no unsaved edit asks nothing", check(self.model.unsavedQuestion == nil && self.model.mayDropUnsaved() && asked.isEmpty, "it asked")) { [self] in
            model.answerUnsaved = { asked.append($0); return answer }
            model.jump(to: "T1.2")
        }
        step("open an edit", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("the question names the item", { [self] in
            guard let question = model.unsavedQuestion else { return "no question" }
            return question.text.contains("T1.2 \(item("T1.2")?.title ?? "")") ? nil : "wrong text: \(question.text)"
        }) { self.model.editCommand = .setTitle("Typed, not saved") }
        step("cancel keeps the plan and the edit", check(self.model.store.name == "Self-test" && self.model.hasDraft("T1.2") && asked.count == 1, "it went on")) { [self] in
            model.selectedItem = "T1.1"
            let other = root.appendingPathComponent("other")
            if !FileManager.default.fileExists(atPath: other.path) { try StoreFolder.create(at: other, name: "Other") }
            model.open(other, remember: false)
        }
        step("review stays and goes to the edit", check(self.model.store.name == "Self-test" && self.model.selectedItem == "T1.2" && self.model.editorOpen, "it did not go to the edit")) { [self] in
            answer = .review
            model.selectedItem = "T1.1"
            model.open(root.appendingPathComponent("other"), remember: false)
        }
        step("quit asks: cancel stays", check(BockaDelegate.quitReply() == .terminateCancel, "quit went on")) { answer = .cancel }
        step("closing the window asks: cancel stays", check(!NSApp.windows.filter(\.isVisible).isEmpty && asked.count >= 4, "it did not ask")) { [self] in
            NSApp.windows.first { $0.isVisible }?.performClose(nil)
            _ = self
        }
        step("a new plan asks first and leaves no folder on cancel", check(asked.count >= 5, "it did not ask")) { [self] in
            model.createPlan(at: root.appendingPathComponent("never"))
        }
        step("the cancelled new plan made nothing", check(!FileManager.default.fileExists(atPath: self.root.appendingPathComponent("never").path), "the folder was made")) {}
        step("the question caps at five", { [self] in
            guard let text = model.unsavedQuestion?.text else { return "no question" }
            return text.contains("and 1 more") ? nil : "wrong text: \(text)"
        }) { [self] in
            for id in ["T1.1", "T1.3", "T1.1.1", "T1", "U1"] { model.form(for: id).draft = Draft(title: "x", size: "", body: "", runsOn: "", repos: "") }
        }
        step("discard drops the edits and goes on", check(self.model.store.name == "Other" && !self.model.hasDraft("T1.2"), "it did not go on")) { [self] in
            answer = .discard
            model.open(root.appendingPathComponent("other"), remember: false)
        }
        step("with nothing unsaved quit goes straight through", check(BockaDelegate.quitReply() == .terminateNow, "quit was stopped")) {}
        step("back to the plan with no question", check(self.model.store.name == "Self-test", "it did not open")) { [self] in
            model.answerUnsaved = { _ in .cancel }
            model.open(plan, remember: false)
            model.sidebar = .project("T")
        }
    }

    private func conflictCopies() {
        step("a conflict copy shows a banner, and the plan stays editable", { [self] in
            guard let banner = model.conflictBanner else { return "no banner" }
            guard banner == "1 sync conflict copy: T1.1 (conflicted copy).md. Two machines changed the same item; merge them by hand." else { return "wrong text: \(banner)" }
            guard model.firstConflictURL?.lastPathComponent == "T1.1 (conflicted copy).md" else { return "wrong file" }
            return model.isEditable ? nil : "the plan is read-only"
        }) { [self] in
            try write("a copy", to: "items/T/T1.1 (conflicted copy).md")
            model.reloadFromDisk()
        }
        step("two copies say so", { [self] in
            model.conflictBanner?.hasPrefix("2 sync conflict copies: ") == true ? nil : "wrong text: \(model.conflictBanner ?? "nil")"
        }) { [self] in
            try write("a copy", to: "items/T/T1.2 (conflicted copy).md")
            model.reloadFromDisk()
        }
        step("removing them clears it", check(self.model.conflictBanner == nil, "the banner stayed")) { [self] in
            try FileManager.default.removeItem(at: plan.appendingPathComponent("items/T/T1.1 (conflicted copy).md"))
            try FileManager.default.removeItem(at: plan.appendingPathComponent("items/T/T1.2 (conflicted copy).md"))
            model.reloadFromDisk()
        }
    }

    private func statusNotes() {
        step("make a partial item", check(self.item("T1.2")?.status == .partial, "not partial")) { [self] in
            model.jump(to: "T1.2")
            model.answer(.statusNote(id: "T1.2", status: .partial), with: "the first note")
        }
        step("the glyph of an item with a note opens the menu", check(self.model.opensMenu(self.item("T1.2")!), "it would toggle")) {}
        step("a toggle does nothing to an item with a note", check(self.item("T1.2")?.status == .partial && self.item("T1.2")?.statusNote == "the first note", "the note was dropped")) { [self] in
            if let target = item("T1.2") { model.toggleStatus(target) }
        }
        step("the note editor starts from the note", check(self.model.prefill(.statusNote(id: "T1.2", status: .partial)) == "the first note", "it starts empty")) {}
        undoable("edit the note", done: self.item("T1.2")?.statusNote == "the second note" && self.item("T1.2")?.status == .partial, undone: self.item("T1.2")?.statusNote == "the first note") { [self] in
            model.answer(.statusNote(id: "T1.2", status: .partial), with: "the second note")
        }
        step("the same note is no change", check(self.item("T1.2")?.statusNote == "the second note", "it changed")) { [self] in
            model.answer(.statusNote(id: "T1.2", status: .partial), with: "the second note")
        }
        undoable("done from the menu drops the note, and history has it", done: self.item("T1.2")?.status == .done && self.item("T1.2")?.statusNote == nil, undone: self.item("T1.2")?.statusNote == "the second note") { [self] in
            if let target = item("T1.2") { model.choose(.done, for: target) }
        }
        step("history shows the dropped note", { [self] in
            model.history(of: "T1.2").flatMap { ChangeLog.lines($0, id: "T1.2") }.contains { $0.contains("the second note") } ? nil : "not in the history"
        }) {}
        step("an item with no note keeps the one click", check(self.item("T1.2")?.status == .open && !self.model.opensMenu(self.item("T1.3")!), "the click changed")) { [self] in
            if let target = item("T1.2") { model.toggleStatus(target) }
        }
    }

    private func sheets() {
        let prompts: [Prompt] = [.newProject, .newItem(parent: "T1"), .moveTo(id: "T1.2"), .hold(id: "T1.2"), .statusNote(id: "T1.2", status: .partial), .statusNote(id: "T1.2", status: .killed)]
        for prompt in prompts {
            step("the sheet \(prompt.id) opens", check(self.model.prompt != nil, "no sheet")) { self.model.prompt = prompt }
            step("the sheet \(prompt.id) closes", noMessage) { self.model.prompt = nil }
        }
        step("the import sheet opens", noMessage) { self.model.importing = true }
        step("the import sheet closes", noMessage) { self.model.importing = false }
    }

    /// Files a person or another build could leave, drawn in the outline and the detail pane.
    private func oddItems() {
        func file(_ id: String, parent: String?, extra: String = "", body: String = "") -> String {
            let parentLine = parent.map { "parent: \($0)\n" } ?? ""
            return "---\nid: \(id)\ntitle: Odd \(id)\nkind: category\nproject: T\n\(parentLine)rank: 900\nstatus: open\n\(extra)reviewed: false\n---\n\(body)"
        }
        step("odd files appear", check(self.item("T7") != nil && self.model.store.readOnlyReason == nil, "they did not load")) { [self] in
            try write(file("T7", parent: "T1", body: "| a | b |\n|---|---|\n| 1 | 2 |\n\n---\n# heading\n\n" + String(repeating: "long line ", count: 3000) + "\n"), to: "items/T/T7.md")
            try write(file("T8", parent: "Z9"), to: "items/T/T8.md")
            try write(file("T9", parent: "T10"), to: "items/T/T9.md")
            try write(file("T10", parent: "T9"), to: "items/T/T10.md")
            try write(file("T11", parent: "T11"), to: "items/T/T11.md")
            try write(file("T12", parent: "T1", extra: "defined_in: T7\nmentions: [T7, R9.9, Z1]\nblocked_by: [R9.9]\nsame_as: [T7]\nrelated: [Z1]\n"), to: "items/T/T12.md")
            try write(file("T13~L12", parent: "T1", extra: "conflicts_with: T7\n"), to: "items/T/T13~L12.md")
            try write(file("T14", parent: "T1", extra: "defined_in: 99-no-such-note\nsize: S/M\n"), to: "items/T/T14.md")
            model.reloadFromDisk()
        }
        for id in ["T", "T7", "T8", "T9", "T10", "T11", "T12", "T13~L12", "T14"] {
            step("detail of \(id)", check(self.model.selectedItem == id, "not selected")) { self.model.jump(to: id) }
        }
        step("a search that finds the unreachable ones", check(self.model.rows.count > 3, "not found")) { self.model.query = "Odd" }
        step("end the search", noMessage) { self.model.query = "" }
        step("every list with the odd files", noMessage) { [self] in
            model.sidebar = .ready
            model.expanded = Set(model.store.items.map(\.id))
        }
        step("the outline with the odd files", noMessage) { self.model.sidebar = .project("T") }
        step("an edit of an item with a two-part size saves", check(self.item("T14")?.title == "Odd T14 edited", "not saved")) { [self] in
            model.selectedItem = "T14"
            try outside { try $0.edit("T14", ItemEdit(title: "Odd T14 edited")) }
        }
        step("remove the odd files", check(self.item("T7") == nil, "still there")) { [self] in
            for id in ["T7", "T8", "T9", "T10", "T11", "T12", "T13~L12", "T14"] {
                try FileManager.default.removeItem(at: plan.appendingPathComponent("items/T/\(id).md"))
            }
            model.selectedItem = nil
            model.reloadFromDisk()
        }
    }

    /// The window reads a plan, and changes one on this machine, on threads of their own while the app
    /// goes on. This run has no person and does both here, waiting, everywhere else; these steps switch
    /// the threads on and try what only they have: a read that comes back to the main thread, where a
    /// change runs, a second change refused and said after the first, and undo asked for meanwhile
    /// taken in order. What is asked for "meanwhile" is asked on the main thread by the change itself,
    /// which waits for it: so it is asked while the change is under way, on any machine.
    private func threads() {
        final class Seen: @unchecked Sendable {
            var onMain = true
            var mainTookNothing = false
        }
        let seen = Seen()
        let model = self.model
        /// Asks on the main thread, from a change that is being written, and waits until it was asked.
        /// As a block of the main thread's loop, which is taken while the window waits for the change;
        /// the main queue is not, from inside a step.
        func meanwhile(_ ask: @escaping () -> Void) {
            let asked = DispatchSemaphore(value: 0)
            RunLoop.main.perform(inModes: [.default]) {
                ask()
                asked.signal()
            }
            if asked.wait(timeout: .now() + 5) == .timedOut { seen.mainTookNothing = true }
        }
        step("a change from outside is read off the main thread and shown", check(self.item("T1.1")?.title == "Read apart", "not shown within five seconds")) { [self] in
            model.message = nil
            model.selfTestUsesThreads = true
            let before = item("T1.1")?.title
            try outside { try $0.edit("T1.1", ItemEdit(title: "Read apart")) }
            if item("T1.1")?.title != before { throw SelfTestProblem("the read was taken at once: it ran on the main thread") }
            awaited = { [self] in item("T1.1")?.title == "Read apart" }
        }
        step("a change is written on a thread of its own", { [self] in
            if seen.onMain { return "the change ran on the main thread" }
            return item("T1.1")?.hold == "apart" ? noMessage() : "the change was not made"
        }) {
            model.perform {
                seen.onMain = Thread.isMainThread
                return try $0.setHold("T1.1", "apart")
            }
        }
        step("a second change while the first is written is refused, and said after it", { [self] in
            if seen.mainTookNothing { return "the main thread took nothing while the change was written" }
            if item("T1.1")?.hold != "first" { return "the first change was not made" }
            if item("T1.2")?.hold == "second" { return "the second change was made" }
            return model.message == NotTaken.whileWritten ? nil : "expected the words for what was not taken, got: \(model.message ?? "nothing")"
        }) {
            model.perform {
                meanwhile { model.perform { try $0.setHold("T1.2", "second") } }
                return try $0.setHold("T1.1", "first")
            }
        }
        // The change, then the two: the first takes back this change, the second the one before it.
        step("undo asked for twice while a change is written is taken in order, after it", { [self] in
            if seen.mainTookNothing { return "the main thread took nothing while the change was written" }
            return item("T1.1")?.hold == "apart" ? noMessage() : "expected the hold of two changes back, got: \(item("T1.1")?.hold ?? "none")"
        }) {
            model.message = nil
            model.perform {
                meanwhile {
                    model.undo()
                    model.undo()
                }
                return try $0.setHold("T1.1", "third")
            }
        }
        step("reading and writing here again", check(self.item("T1.1")?.hold == nil, "the hold is still there")) {
            model.selfTestUsesThreads = false
            // no read asked for on a thread may land after this
            model.reader.changed()
            model.perform { try $0.setHold("T1.1", nil) }
        }
    }

    private func outsideWriters() {
        step("select for the outside writers", noMessage) { self.model.jump(to: "T1.2") }
        step("an outside edit shows in the open pane", check(self.item("T1.2")?.title == "Changed outside", "not reloaded")) { [self] in
            try outside { try $0.edit("T1.2", ItemEdit(title: "Changed outside")) }
        }
        step("undo after an outside change to that item is refused", refused("changed on disk")) { [self] in
            model.perform { try $0.setHold("T1.1", "x") }
            try outside { try $0.setHold("T1.1", "y") }
            model.undo()
        }
        step("clear", noMessage) { [self] in
            model.message = nil
            try outside { try $0.setHold("T1.1", nil) }
        }
        step("open the editor before an outside change", check(self.model.editorOpen, "the editor did not open")) { self.model.editCommand = .open }
        step("the file changes under the open editor", check(self.model.editorOpen, "the editor closed")) { [self] in
            try outside { try $0.edit("T1.2", ItemEdit(title: "Changed again")) }
        }
        step("save over an outside change is refused", refused("changed on disk")) { self.model.editCommand = .save }
        step("cancel it", check(!self.model.editorOpen && self.item("T1.2")?.title == "Changed again", "the outside change was lost")) { [self] in
            model.message = nil
            model.editCommand = .cancel
        }
        step("the selected item moves to another project", check(self.item("T1.2")?.project == "U", "not moved")) { [self] in
            try outside { try $0.move("T1.2", parent: "U1") }
        }
        step("the selected item's file is deleted", check(self.item("T1.2") == nil, "still there")) { [self] in
            try FileManager.default.removeItem(at: plan.appendingPathComponent("items/U/T1.2.md"))
            model.reloadFromDisk()
        }
        step("commands with a deleted selection do not write", check(self.model.newItemParent != "T1.2", "the deleted item is the new parent")) { [self] in
            model.moveSelected(by: 1)
        }
        step("the open project is deleted", check(self.item("U") == nil, "still there")) { [self] in
            model.sidebar = .project("U")
            model.selectedItem = "U1.1"
            try FileManager.default.removeItem(at: plan.appendingPathComponent("items/U"))
            model.reloadFromDisk()
        }
        step("undo into what is gone is refused, not a crash", { nil }) { [self] in
            model.undo()
            model.message = nil
        }
        step("back to a project", noMessage) { [self] in
            model.message = nil
            model.sidebar = .project("T")
        }
    }

    /// Records what the app would hand to Dojo, so no line ever leaves a self-test.
    private final class Recorder: PushTransport {
        var sent: [PushMessage] = []
        func send(_ messages: [PushMessage]) { sent += messages }
    }

    private let recorder = Recorder()
    private var pushed: String?

    private func said(_ pane: String, _ text: String) -> String { "\(pane): the owner changed \(pushed ?? "?") in Bocka: \(text) (bocka show \(pushed ?? "?"))" }
    private var sent: [String] { recorder.sent.map { "\($0.pane): \($0.text)" } }

    /// The owner's changes gather, then go one line each to the claim holder's pane, else the coordinator.
    private func pushes() {
        step("the owner's change waits for the batch", check(self.model.notices.pending.count == 1 && self.recorder.sent.isEmpty,
                                                              "pending \(self.model.notices.pending.count), sent \(self.sent)")) { [self] in
            model.notices.transport = recorder
            model.notices.delay = 60
            model.notices.coordinator = { _ in "coordinator" }
            model.notices.machine = { "selftest" }
            pushed = model.perform { try $0.create(parent: "T1", title: "Pushed") }?.createdID
        }
        step("with nobody holding it the coordinator hears", check(self.sent == [self.said("coordinator", "new: Pushed")]
                && self.model.notices.pending.isEmpty, "sent \(self.sent)")) { [self] in
            model.notices.flush()
        }
        step("the owner holds and undoes on an item another session claimed", check(self.model.notices.pending.count == 2, "pending \(self.model.notices.pending.count)")) { [self] in
            recorder.sent = []
            let id = pushed ?? "?"
            try outside { try $0.claim(id, as: "worker", place: ClaimPlace(pane: "worker", machine: "selftest")) }
            model.perform { try $0.setHold(id, "wait") }
            model.undo()
        }
        step("the claim holder's pane hears each, in order", check(self.sent == [self.said("worker", "held: wait"), self.said("worker", "hold removed")],
                                                                   "sent \(self.sent)")) { [self] in
            model.notices.flush()
        }
        step("the batch goes out by itself after the delay", check(self.sent == [self.said("worker", "held: again")] && self.model.notices.pending.isEmpty,
                                                                   "sent \(self.sent)")) { [self] in
            recorder.sent = []
            model.notices.delay = 0.03
            model.perform { try $0.setHold(pushed ?? "?", "again") }
        }
        step("a claim made on another machine goes to the coordinator", check(self.sent == [self.said("coordinator", "hold removed")], "sent \(self.sent)")) { [self] in
            recorder.sent = []
            model.notices.machine = { "another" }
            model.perform { try $0.setHold(pushed ?? "?", nil) }
            model.notices.flush()
        }
        step("with no transport nothing gathers", check(self.model.notices.pending.isEmpty && self.recorder.sent.isEmpty, "pending \(self.model.notices.pending.count)")) { [self] in
            recorder.sent = []
            model.notices.transport = nil
            model.perform { try $0.setHold(pushed ?? "?", "unsent") }
        }
        step("put back", noMessage) { [self] in
            model.perform { try $0.setHold(pushed ?? "?", nil) }
            model.notices.delay = 5
        }
    }

    /// Dojo's list, as a file of the test's own, written by a writer that runs (this process).
    private func live(_ panes: [[String: Any]], pid: Int32 = ProcessInfo.processInfo.processIdentifier) throws {
        let object: [String: Any] = ["pid": Int(pid), "started": "2026-11-10T12:00:00Z", "panes": panes]
        try JSONSerialization.data(withJSONObject: object).write(to: model.liveFile)
        model.refreshLive()
    }

    private func worker(_ state: String, minutes: Double) -> [String: Any] {
        let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-minutes * 60))
        return ["name": "worker", "kind": "claude", "host": "", "state": state, "since": since, "label": pushed ?? ""]
    }

    private var liveText: String? { model.store.item(pushed ?? "?").flatMap(model.liveStatus)?.text }

    /// In progress says where a claim's work is, from Dojo's list, and flags what may have stopped.
    /// The pushed item is claimed by "worker" in its own pane "worker" on machine "selftest" (pushes()).
    private func liveLink() {
        step("no Dojo, nothing said", check(self.liveText == nil && self.model.livePanes == nil, "said \(self.liveText ?? "")")) { [self] in
            model.liveFile = root.appendingPathComponent("live.json")
            model.notices.machine = { "selftest" }
            model.refreshLive()
            model.sidebar = .inProgress
        }
        step("idle twenty minutes holding it is flagged", check(self.model.store.item(self.pushed ?? "?").flatMap(self.model.liveStatus)
                == LiveStatus(pane: "worker", state: "idle", text: "in worker, idle 20m", flagged: true), "said \(self.liveText ?? "nothing")")) { [self] in
            try live([worker("idle", minutes: 20.2)])
        }
        step("at work it is not", check(self.liveText == "in worker, working", "said \(self.liveText ?? "nothing")")) { [self] in
            try live([worker("running", minutes: 1)])
        }
        step("a closed pane is flagged", check(self.liveText == "worker is not open in Dojo", "said \(self.liveText ?? "nothing")")) { [self] in
            try live([])
        }
        step("a list its writer left behind is no Dojo", check(self.liveText == nil, "said \(self.liveText ?? "")")) { [self] in
            // A crash leaves the file behind; a writer that does not run reads as no Dojo
            try live([worker("idle", minutes: 20)], pid: Int32.max)
        }
        step("a claim from another machine says nothing", check(self.liveText == nil, "said \(self.liveText ?? "")")) { [self] in
            try live([worker("idle", minutes: 20)])
            model.notices.machine = { "another" }
        }
        step("put the live link back", noMessage) { [self] in
            model.notices.machine = { "selftest" }
            try? FileManager.default.removeItem(at: model.liveFile)
            model.refreshLive()
        }
    }

    private func brokenStores() {
        step("a store with a load error opens read-only", check(self.model.store.readOnlyReason != nil && !self.model.isEditable, "it is not read-only") ) { [self] in
            try write("not a plan file", to: "items/T/T1.3.md")
            model.reloadFromDisk()
        }
        for entry in [SidebarEntry.ready, .inProgress, .needsYou, .project("T")] {
            step("read-only sidebar: \(entry)", noMessage) { self.model.sidebar = entry }
        }
        step("read-only detail", noMessage) { self.model.jump(to: "T1.1") }
        step("a read-only store refuses a write", refused("read-only")) { self.model.claim("T1.1") }
        step("undo on a read-only store is refused", refused("read-only")) { [self] in
            model.message = nil
            model.undo()
        }
        step("a folder that is not there", refused("not there")) { [self] in
            model.open(root.appendingPathComponent("gone"), remember: false)
        }
        step("a folder that is not a plan", refused("not a plan folder")) { [self] in
            try FileManager.default.createDirectory(at: root.appendingPathComponent("empty"), withIntermediateDirectories: true)
            model.open(root.appendingPathComponent("empty"), remember: false)
        }
        step("a newer format", refused("Update Bocka")) { [self] in
            let dir = root.appendingPathComponent("newer")
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("items"), withIntermediateDirectories: true)
            try write("format: 99\nname: Later\n", to: StoreMarkerFile.fileName, in: dir)
            model.open(dir, remember: false)
        }
        step("the folder goes away while open", { nil }) { [self] in
            model.message = nil
            try FileManager.default.moveItem(at: plan, to: root.appendingPathComponent("moved"))
            model.reloadFromDisk()
        }
        step("a write to a folder that went away is refused, not a crash", { [self] in
            model.message == nil ? "no refusal" : nil
        }) { self.model.claim("T1.1") }
        step("back to the welcome view", check(!self.model.hasStore, "a store is still open")) { [self] in
            model.message = nil
            model.closeStore()
        }
        step("open again from the welcome view", check(self.model.hasStore, "it did not open")) { [self] in
            model.open(root.appendingPathComponent("moved"), remember: false)
            model.message = nil
        }
        step("import a plan file and open it", check(self.item("R1.1") != nil, "the import did not open")) { [self] in
            try write("## R1 - One\n\n- [ ] **R1.1 Alpha** (M).\n", to: "plan.md", in: root)
            let out = root.appendingPathComponent("imported")
            _ = try ImportOutcome.run(plan: root.appendingPathComponent("plan.md"), archive: nil, out: out, readOnly: false, requireEmpty: true)
            model.open(out, remember: false)
        }
    }

    /// `--selftest-walk <dir>`: draw every item and note of a store, read only. For a scratch copy of
    /// a real plan, because the odd cases in real text are ones nobody thought to write down.
    /// One page gives way to another, and the window still knows where the plan is. Each page's content
    /// tells the model its place as it comes into the window and takes the word back as it leaves; the
    /// new one can be in before the old one is out, and the old one once took back the new one's word.
    /// In another app a plan with no place takes no key, so there this was a plan that could not be
    /// used; here it shows as the place being unknown. On a plan of its own, so nothing else is disturbed.
    private func planKeepsItsPlace() {
        let again = root.appendingPathComponent("again")
        func placeIsKnown() -> String? {
            guard let window = model.planWindow else { return "the plan has no window" }
            guard let area = model.planArea else { return "the window does not know where the plan is" }
            return area.window === window ? nil : "the plan's place is a view that is not in its window"
        }
        step("a plan of its own is opened, and the window knows where it is", { [self] in
            model.hasStore ? placeIsKnown() : "the plan did not open"
        }) { [self] in
            model.message = nil
            try StoreFolder.create(at: again, name: "Again")
            model.open(again, remember: false)
        }
        step("back at the first page", check(!self.model.hasStore, "the plan is still open")) { self.model.closeStore() }
        step("the plan again: the page that left did not take its place away", { [self] in
            model.hasStore ? placeIsKnown() : "the plan did not open"
        }) { [self] in
            model.open(again, remember: false)
        }
        step("and a third time, by way of the first page", { [self] in
            model.hasStore ? placeIsKnown() : "the plan did not open"
        }) { [self] in
            model.closeStore()
            model.open(again, remember: false)
        }
    }

    // MARK: The main thread's pauses on a large plan

    private var beat: Timer?
    private var lastBeat: TimeInterval?
    private var longestPause: TimeInterval = 0
    private var measured: [(what: String, ms: Int)] = []
    /// The window's bound for a pause, as the Ubuntu window's thread check has it. Said, not
    /// yet required.
    static let pauseBound = 50
    /// The measures of the large plan in one line, once all were taken.
    private var pausesSaid: String?

    /// Begins a measure of the main thread: a tick every five milliseconds on its loop, and the longest
    /// time between two. A tick that comes late was kept waiting by whatever the main thread was doing,
    /// so the longest gap is the longest it was held: what someone at the window would have felt.
    private func beginMeasure() {
        if beat == nil {
            let timer = Timer(timeInterval: 0.005, repeats: true) { [weak self] _ in
                guard let self else { return }
                let now = ProcessInfo.processInfo.systemUptime
                if let last = self.lastBeat { self.longestPause = max(self.longestPause, now - last) }
                self.lastBeat = now
            }
            RunLoop.main.add(timer, forMode: .common)
            beat = timer
        }
        lastBeat = ProcessInfo.processInfo.systemUptime
        longestPause = 0
    }

    /// Ends the measure that `beginMeasure` began, under a name for the line at the end.
    private func endMeasure(_ what: String) {
        measured.append((what, Int((longestPause * 1000).rounded())))
    }

    /// A plan of its own with one project of 4,000 items, shown; reading and writing on their threads as
    /// in a run with a person. What is measured is what is left on the main thread then: putting the
    /// plan into the window. Each step begins a measure, does one thing and ends the measure when the
    /// window has settled; the last prints them in one line. Nothing is required of the numbers yet:
    /// this is the measure, and the bound comes with the repair.
    private func pauses() {
        let large = root.appendingPathComponent("large")
        let count = 4000
        step("a plan with a project of \(count) items", check(self.model.store.items.count >= count, "the large plan did not open whole")) { [self] in
            model.message = nil
            try StoreFolder.create(at: large, name: "Large")
            model.open(large, remember: false)
            model.answer(.newProject, with: "K", second: "Bulk")
            model.answer(.newItem(parent: "K"), with: "Small item 1")
            let first = large.appendingPathComponent("items/K/K1.md")
            let text = try String(contentsOf: first, encoding: .utf8)
            guard text.contains("id: K1\n"), text.contains("title: Small item 1\n") else {
                throw SelfTestProblem("an item's file does not read as this step expects")
            }
            for n in 2...count {
                let copy = text.replacingOccurrences(of: "id: K1\n", with: "id: K\(n)\n")
                    .replacingOccurrences(of: "title: Small item 1\n", with: "title: Small item \(n)\n")
                try Data(copy.utf8).write(to: large.appendingPathComponent("items/K/K\(n).md"))
            }
            model.sidebar = .ready
            model.reloadFromDisk()
        }
        step("the large plan is read again off the main thread", { [self] in
            endMeasure("as the plan was read again")
            return item("K2")?.title == "Read again" ? nil : "the change from outside was not shown within five seconds"
        }) { [self] in
            model.selfTestUsesThreads = true
            var writer = try Mutator(dir: large, actor: "other")
            _ = try writer.edit("K2", ItemEdit(title: "Read again"))
            beginMeasure()
            model.reloadFromDisk()
            awaited = { [self] in item("K2")?.title == "Read again" }
        }
        step("its project of \(count) items is shown", { [self] in
            endMeasure("as the project was shown")
            return model.rows.count >= count ? nil : "the project shows \(model.rows.count) rows"
        }) { [self] in
            beginMeasure()
            model.sidebar = .project("K")
        }
        step("a change with the project shown", { [self] in
            endMeasure("at a change")
            return item("K1")?.hold == "measured" ? noMessage() : "the change was not made"
        }) { [self] in
            beginMeasure()
            model.perform { try $0.setHold("K1", "measured") }
            awaited = { [self] in item("K1")?.hold == "measured" }
        }
        step("an undo with the project shown", { [self] in
            endMeasure("at an undo")
            return item("K1")?.hold == nil ? noMessage() : "the undo did not take the change back"
        }) { [self] in
            beginMeasure()
            model.undo()
            awaited = { [self] in item("K1")?.hold == nil }
        }
        step("a jump draws a card inside a distant group", { [self] in
            model.rows.count >= count && model.lastJumpDrawn == model.rows[count / 2 + 1].id ? nil : "the middle card never drew"
        }) { [self] in
            guard model.rows.count >= count else { throw SelfTestProblem("the project is incomplete") }
            let target = model.rows[count / 2 + 1].id
            model.lastJumpDrawn = nil
            model.jump(to: target)
            awaited = { [self] in model.lastJumpDrawn == target }
        }
        step("a jump draws a distant card", { [self] in
            model.lastJumpDrawn == model.rows.last?.id ? nil : "the last card never drew"
        }) { [self] in
            guard let target = model.rows.last?.id else { throw SelfTestProblem("no row to jump to") }
            model.lastJumpDrawn = nil
            model.jump(to: target)
            awaited = { [self] in model.lastJumpDrawn == target }
        }
        step("the pauses are said", noMessage) { [self] in
            // Working the rows out, by itself: the window asks for them at every drawing.
            var rows = Int.max
            for _ in 0..<3 {
                let began = ProcessInfo.processInfo.systemUptime
                _ = model.rows.count
                rows = min(rows, Int(((ProcessInfo.processInfo.systemUptime - began) * 1000).rounded()))
            }
            model.selfTestUsesThreads = false
            // no read asked for on a thread may land after this
            model.reader.changed()
            beat?.invalidate()
            beat = nil
            let said = measured.map { "\($0.ms) ms \($0.what)" }.joined(separator: ", ")
            print("selftest: a project of \(count) items shown: longest observed main loop gaps were \(said). Working out its rows once takes \(rows) ms")
            let longest = measured.map(\.ms).max() ?? 0
            let verdict = longest <= Self.pauseBound ? "within" : "over"
            pausesSaid = "selftest: pauses measured, \(measured.count) of 4, \(count) items, bound \(Self.pauseBound) ms: "
                + measured.map { "\($0.what) \($0.ms) ms" }.joined(separator: ", ")
                + "; rows \(rows) ms; longest \(longest) ms, \(verdict) the bound"
        }
    }

    private func walkARealCopy() {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--selftest-walk"), flag + 1 < arguments.count else { return }
        let url = URL(fileURLWithPath: arguments[flag + 1])
        guard let store = try? Store.load(url) else {
            step("the walk's store loads", { "it did not load" }) {}
            return
        }
        step("open the store to walk", check(self.model.store.items.count == store.items.count, "wrong store")) { self.model.open(url, remember: false) }
        for item in store.items {
            step("walk \(item.id)", noMessage) { self.model.jump(to: item.id) }
        }
        for note in store.notes {
            step("walk the note \(note.name)", noMessage) { self.model.sidebar = .note(note.name) }
        }
        for entry in [SidebarEntry.ready, .inProgress, .needsYou] {
            step("walk the list \(entry)", noMessage) { self.model.sidebar = entry }
        }
    }
}
