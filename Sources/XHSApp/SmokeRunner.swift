import AppKit
import BockaUI
import SwiftTerm
import XHSCore

/// Offscreen scenarios and screenshot staging run only in the isolated smoke process.
extension AppModel {
    // MARK: smoke test

    /// DOJO_SMOKE=1: open one pane running `echo ok` (locally, or on DOJO_SMOKE_HOST over ssh), check its screen
    /// and the bus, then quit.
    /// Whether `view` has landed in a window at least `minAttachCount` times, is visible, and has non-trivial
    /// bounds enclosing the smoke click point `(20, 20)`.
    static func isClickReady(_ view: TerminalPane, minAttachCount: Int = 1) -> Bool {
        view.window != nil
            && view.windowAttachCount >= minAttachCount
            && !view.isHiddenOrHasHiddenAncestor
            && view.bounds.width > 20
            && view.bounds.height > 20
    }

    /// Clears `firstResponder` and clicks `(20, 20)` inside `view`, returning whether `view` became first responder.
    static func clickToFocus(_ view: TerminalPane) -> Bool {
        // Focus comes from the click, not from the model, as in the window.
        let windowNumber = view.window?.windowNumber ?? 0
        view.window?.makeFirstResponder(nil)
        if let down = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                                         timestamp: 0, windowNumber: windowNumber, context: nil, eventNumber: 0,
                                         clickCount: 1, pressure: 1) {
            view.mouseDown(with: down)
        }
        if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 20, y: 20), modifierFlags: [],
                                       timestamp: 0, windowNumber: windowNumber, context: nil, eventNumber: 0,
                                       clickCount: 1, pressure: 0) {
            view.mouseUp(with: up)
        }
        return view.window?.firstResponder === view
    }

    private static func waitUntil(deadline: Date, condition: @MainActor () -> Bool) async -> Bool {
        while !condition() {
            if Date() >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return true
    }

    /// Drives the smoke swap -> tab -> click -> type sequence by waiting for actual window attachment and layout
    /// conditions instead of blind fixed delays.
    @discardableResult
    func runSmokeSwapTabClick(name: String, partner: String, typed: String, deadline: Date,
                              onFailure: (String) -> Void) async -> Bool {
        guard let item1 = items.first(where: { $0.name == name }),
              let item2 = items.first(where: { $0.name == partner }) else {
            onFailure("missing smoke panes \(name)/\(partner)")
            return false
        }
        let view1 = item1.view
        let view2 = item2.view

        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: 1) && Self.isClickReady(view2, minAttachCount: 1)
        }) else {
            onFailure("panes did not land in a window before swap (window \(view1.window != nil), attaches \(view1.windowAttachCount))")
            return false
        }

        swap(name, with: partner)
        CATransaction.flush()
        try? await Task.sleep(for: .milliseconds(20))
        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: 1)
        }) else {
            onFailure("pane left the window after swap")
            return false
        }

        let nextAttach = view1.windowAttachCount + 1
        show(tab: item1.id)
        guard await Self.waitUntil(deadline: deadline, condition: {
            Self.isClickReady(view1, minAttachCount: nextAttach)
        }) else {
            onFailure("pane did not land in tab before click (window \(view1.window != nil), attaches \(view1.windowAttachCount)/\(nextAttach))")
            return false
        }

        guard Self.clickToFocus(view1) else {
            onFailure("a click did not focus the pane")
            return false
        }
        checkPanePointer(view1)
        guard !typed.isEmpty else { return true }
        for character in typed + "\r" {
            let c = String(character)
            if let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                            windowNumber: view1.window?.windowNumber ?? 0, context: nil,
                                            characters: c, charactersIgnoringModifiers: c, isARepeat: false,
                                            keyCode: character == "\r" ? 36 : 0) {
                view1.keyDown(with: event)
            }
        }
        return true
    }

    func runSmoke() {
        let name = "shell-1"
        let host = ProcessInfo.processInfo.environment["DOJO_SMOKE_HOST"] ?? ""
        if let problem = addPane(kind: .shell, host: host, name: name) {
            print("DOJO_SMOKE failed: \(problem)")
            exit(1)
        }
        let deadline = Date().addingTimeInterval(15)
        // A local pane gets a line typed in through the view, as keys, once re-parenting has settled.
        let typed = host.isEmpty ? "typed" : ""
        let expected = host.isEmpty ? "ok typed" : "ok"
        if host.isEmpty {
            // A second pane, swapped with the first as a drag would do it, then the first shown in its own tab:
            // re-parented twice, it must still take keys.
            addPane(kind: .shell, host: "", name: "shell-2")
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.runSmokeSwapTabClick(name: name, partner: "shell-2", typed: typed, deadline: deadline) { reason in
                    print("DOJO_SMOKE failed: \(reason)")
                    exit(1)
                }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.failIfSeen()
                let screen = self.items.first(where: { $0.name == name })?.view.screenText() ?? ""
                if self.bus.info(name)?.state == .exited, screen.contains(expected), self.problem.isEmpty {
                    timer.invalidate()
                    Task { await self.finishSmoke(name) }
                } else if Date() > deadline {
                    timer.invalidate()
                    print("DOJO_SMOKE failed: state \(self.bus.info(name)?.state.rawValue ?? "none"), screen \(screen.debugDescription), problem \(self.problem.debugDescription)")
                    exit(1)
                }
            }
        }
    }

    /// A smoke that reached the owner's screen or keyboard ends there, saying what did.
    private func failIfSeen() {
        let problems = Headless.problems
        guard !problems.isEmpty else { return }
        for problem in problems { print("DOJO_SMOKE failed: \(problem)") }
        closeAll()
        exit(1)
    }

    /// What a pane is given, and what a login shell finds, as a pane runs it: the throwaway home, and no way to
    /// the owner's. A login shell reads the owner's profile, so it is the one to ask, not this process.
    private func proveContained() async {
        let home = state.root.deletingLastPathComponent().path
        let real = Headless.realHome
        let pane = Launcher.paneEnvironment(from: ProcessInfo.processInfo.environment, adding: [:])
        let shell = #"printf '<%s>' "$HOME""#
        let shim = #"test -e "$HOME/.dojo/dojo-mcp.py" && echo shim-found"#
        let contained = await Launcher.helpLists("<\(home)>", command: shell, loginShell: loginShell)
        let owners = await Launcher.helpLists("<\(real)>", command: shell, loginShell: loginShell)
        let foundShim = await Launcher.helpLists("shim-found", command: shim, loginShell: loginShell)
        guard pane["HOME"] == home, contained, !owners, !foundShim else {
            print("DOJO_SMOKE failed: a pane's home is \(pane["HOME"] ?? "unset"), in a login shell contained \(contained), the owner's \(owners), Dojo shim found \(foundShim)")
            exit(1)
        }
    }

    /// The cue on the pane header follows the keys: after a click, to a tab, to the overview, and to the pane
    /// that takes the place of one closed.
    private func proveFocus(_ name: String) async {
        func expect(_ pane: String, after step: String) async {
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard let id = items.first(where: { $0.name == pane })?.id, focusedPane == id else {
                let actual = items.first { $0.id == focusedPane }?.name ?? "no pane"
                print("DOJO_SMOKE failed: after \(step) the cue is on \(actual), not \(pane)")
                exit(1)
            }
            expectLit(pane, after: step)
        }
        await expect(name, after: "a click")
        // Dimming follows a click, a digit on the Tabs menu, and stays put while the keys are in no pane.
        if let other = items.first(where: { $0.name != name }) {
            show(tab: nil)
            await expect(name, after: "the overview")
            click(other.view)
            await expect(other.name, after: "a click on the other pane")
            other.view.window?.makeFirstResponder(nil)
            try? await Task.sleep(nanoseconds: 300_000_000)
            expectLit(other.name, after: "the keys leaving every pane")
            var last = other.name
            for (i, agent) in agents.prefix(8).enumerated() {
                press(digit: i + 2)
                await expect(agent.name, after: "Cmd-\(i + 2)")
                last = agent.name
            }
            press(digit: 1)
            await expect(last, after: "Cmd-1")
            click(items.first { $0.name == name }!.view)
            await expect(name, after: "a click back")
        }
        addPane(kind: .shell, host: "", name: "shell-3")
        show(tab: items.last?.id)
        await expect("shell-3", after: "showing a tab")
        show(tab: nil)
        await expect("shell-3", after: "showing the overview")
        close("shell-3")
        await expect(name, after: "closing the pane with the keys")
    }

    /// D80: Cmd-Return through the menu bar reaches the pane with the keys.
    private func proveSendNow(_ name: String) {
        sentNow = nil
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: mainWindow?.windowNumber ?? 0,
                                           context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
              NSApp.mainMenu?.performKeyEquivalent(with: event) == true, sentNow == name else {
            print("DOJO_SMOKE failed: Cmd-Return went to \(sentNow ?? "no pane"), not \(name)")
            exit(1)
        }
    }

    /// D81: the menu bar has Cmd-V as Paste for whatever holds the keys, and that is the pane, which pastes from
    /// a clipboard of the smoke's own. A smoke is never in front, so AppKit has no key window to send the menu's
    /// action to: it goes to the window's first responder here.
    private func provePaste(_ name: String) async {
        guard let view = items.first(where: { $0.name == name })?.view else { return }
        var paste: NSMenuItem?
        for menu in NSApp.mainMenu?.items ?? [] {
            for item in menu.submenu?.items ?? [] where item.keyEquivalent == "v" && item.keyEquivalentModifierMask == .command {
                paste = item
            }
        }
        guard let paste, let action = paste.action, paste.target == nil, view.window?.firstResponder === view,
              view.validateUserInterfaceItem(paste) else {
            print("DOJO_SMOKE failed: Cmd-V is not Paste for the pane with the keys (\(paste?.title ?? "no such key"))")
            exit(1)
        }
        let board = NSPasteboard(name: NSPasteboard.Name("dojo-smoke-\(getpid())"))
        board.clearContents()
        board.setString("pasted", forType: .string)
        var sent: [UInt8] = []
        view.clipboard = board
        view.onSend = { sent += $0 }
        NSApp.sendAction(action, to: view.window?.firstResponder, from: paste)
        try? await Task.sleep(nanoseconds: 300_000_000)
        view.onSend = nil
        view.clipboard = .general
        board.releaseGlobally()
        guard String(decoding: sent, as: UTF8.self).contains("pasted") else {
            print("DOJO_SMOKE failed: Cmd-V sent \(String(decoding: sent, as: UTF8.self).debugDescription), not the clipboard's text")
            exit(1)
        }
    }

    private func expectLit(_ pane: String, after step: String) {
        let lit = items.filter { !$0.view.dimmed }.map(\.name)
        guard lit == [pane] else {
            print("DOJO_SMOKE failed: after \(step) the lit panes are \(lit), not \(pane)")
            exit(1)
        }
    }

    private func click(_ view: TerminalPane) {
        let down = NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                      windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
        let up = NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                    windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0)
        if let down, let up {
            view.mouseDown(with: down)
            view.mouseUp(with: up)
        }
    }

    /// Cmd and a digit, through the menu bar as a key press goes.
    private func press(digit: Int) {
        let key = String(digit)
        // SwiftUI fills a menu's ForEach when the menu is about to show, and an app that is never in front
        // does not get that far by itself.
        if let tabs = NSApp.mainMenu?.items.first(where: { $0.title == "Tabs" })?.submenu { tabs.delegate?.menuNeedsUpdate?(tabs) }
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: mainWindow?.windowNumber ?? 0,
                                           context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0),
              NSApp.mainMenu?.performKeyEquivalent(with: event) == true else {
            print("DOJO_SMOKE failed: Cmd-\(digit) did nothing")
            exit(1)
        }
    }

    /// Sends a pane the hook events a harness would.
    private func smokeHooks(_ pane: String, _ events: [[String: Any]]) {
        for event in events {
            _ = bus.handle(path: "/hook", token: tokens[pane], body: (try? JSONSerialization.data(withJSONObject: event)) ?? Data())
        }
    }

    /// The whole path from a hook to what the owner sees, on the second pane: a prompt behind another tab,
    /// reported twice as Claude Code does, then answered, then a finished turn.
    private func proveAttention(_ name: String) async {
        guard let first = items.first(where: { $0.name == name }), let second = items.first(where: { $0.name != name }) else { return }
        // D23: macOS shows the Dock badge only for an app that asked for badges. The smoke cannot see the
        // Dock, so it checks the ask.
        guard Notifier.options.contains(.alert), Notifier.options.contains(.badge) else {
            print("DOJO_SMOKE failed: the app asks for \(Notifier.options), not alerts and badges")
            exit(1)
        }
        func expect(_ step: String, waiting wanted: Int, unseen seen: Bool, notified: [String]) async {
            try? await Task.sleep(nanoseconds: 300_000_000)
            let badge = NSApp.dockTile.badgeLabel
            guard waiting == wanted, unseen.contains(second.id) == seen, smokeNotified == notified, (badge != nil) == !unseen.isEmpty else {
                print("DOJO_SMOKE failed: after \(step): waiting \(waiting), unseen \(unseen.count), badge \(badge ?? "none"), notified \(smokeNotified)")
                exit(1)
            }
        }
        let prompt = "\(second.name) prompt", finished = "\(second.name) finished"
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        smokeHooks(second.name, [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "PermissionRequest"],
                                 ["hook_event_name": "Notification", "notification_type": "permission_prompt"]])
        await expect("a prompt behind a tab", waiting: 1, unseen: true, notified: [prompt])
        show(tab: second.id)
        await expect("viewing it", waiting: 1, unseen: false, notified: [prompt])
        smokeHooks(second.name, [["hook_event_name": "PostToolUse"]])
        await expect("answering it", waiting: 0, unseen: false, notified: [prompt])
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        smokeHooks(second.name, [["hook_event_name": "Stop"], ["hook_event_name": "Stop"]])
        await expect("a finish behind a tab", waiting: 0, unseen: true, notified: [prompt, finished])
        show(tab: nil)
        await expect("the overview, which is not viewing it", waiting: 0, unseen: true, notified: [prompt, finished])
        show(tab: second.id)
        await expect("opening its tab", waiting: 0, unseen: false, notified: [prompt, finished])
        show(tab: first.id)
        try? await Task.sleep(nanoseconds: 300_000_000)
        show(tab: nil)
    }

    private func finishSmoke(_ name: String) async {
        if bus.info(name)?.host.isEmpty == true {
            await proveContained()
            await proveFocus(name)
            proveSendNow(name)
            await provePaste(name)
            await proveAttention(name)
        }
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/panes")!)
        request.httpMethod = "POST"
        request.setValue(tokens[name], forHTTPHeaderField: "X-Dojo-Token")
        request.timeoutInterval = 5
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["you"] as? String == name else {
            print("DOJO_SMOKE failed: the bus did not answer on 127.0.0.1:\(port)")
            exit(1)
        }
        await proveLive(name)
        await proveOutside()
        let host = bus.info(name)?.host ?? ""
        let location = host.isEmpty ? "locally" : "on \(host) (\(remoteShells[name] == .windows ? "Windows" : "POSIX") shell)"
        let dims = items.first(where: { $0.name == name })?.view.terminalDimensions
        let font = items.first(where: { $0.name == name })?.view.font
        failIfSeen()
        let tab = shown.pane == nil ? "the overview" : "its own tab"
        print("DOJO_SMOKE ok: pane \(name) echoed the typed line \(location) in \(tab), the bus answered on 127.0.0.1:\(port), terminal \(dims?.cols ?? 0)x\(dims?.rows ?? 0), font \(font?.fontName ?? "none") \(font?.pointSize ?? 0)")
        // DOJO_SMOKE_SHOT=<file.png>: a picture of the overview with both panes, for a look at the chrome.
        if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT"], !shot.isEmpty {
            let window = items.first(where: { $0.name == name })?.view.window
            items.first { $0.name != name }?.view.show(Array(AppModel.sample.utf8))
            // One pane in each state a smoke does not reach by itself. No hook reports starting.
            for pane in ["shell-3", "shell-4", "shell-5"] { addPane(kind: .shell, host: "", name: pane) }
            show(tab: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                self.bus.setState("shell-5", .starting)
                self.smokeHooks("shell-3", [["hook_event_name": "UserPromptSubmit"]])
                self.smokeHooks("shell-4", [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "PermissionRequest"]])
                self.smokeHooks("shell-2", [["hook_event_name": "UserPromptSubmit"], ["hook_event_name": "Stop"]])
                // DOJO_SMOKE_SHOT_LABELS=1: D15's labels and idle flag in the picture.
                if ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_LABELS"] == "1" { self.smokeLabels() }
                self.failIfSeen()
                self.write(shot: shot, of: window)
                // DOJO_SMOKE_SHOT_PICKER=<file.png>: the picker as well, drawn in the window.
                guard let picker = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_PICKER"], !picker.isEmpty else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Task { await self.endSmoke() } }
                    return
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    self.picking = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        self.failIfSeen()
                        self.write(shot: picker, of: window)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { Task { await self.endSmoke() } }
                    }
                }
            }
            return
        }
        await endSmoke()
    }

    /// D15: a label set over the bus reaches the bus and the throwaway live.json within its second, and
    /// clears again, so the pictures after it look as before.
    private func proveLive(_ name: String) async {
        func label(_ text: String) async -> Bool {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/label")!)
            request.httpMethod = "POST"
            request.setValue(tokens[name], forHTTPHeaderField: "X-Dojo-Token")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["text": text])
            request.timeoutInterval = 5
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { return false }
            return (response as? HTTPURLResponse)?.statusCode == 200 && bus.info(name)?.label == text
        }
        guard await label("SMOKE1") else {
            print("DOJO_SMOKE failed: the bus did not take the pane's label")
            exit(1)
        }
        try? await Task.sleep(nanoseconds: UInt64((LiveState.interval + 0.5) * 1_000_000_000))
        let listed = LiveState.read(state.liveFile)?.first { $0["name"] as? String == name }
        guard listed?["label"] as? String == "SMOKE1", listed?["state"] as? String == bus.info(name)?.state.rawValue else {
            print("DOJO_SMOKE failed: live.json has \(String(describing: listed)), not the pane with its label")
            exit(1)
        }
        _ = await label("")
    }

    /// The pictures' labels: one pane flagged idle with a claim, one at work with one, as if twelve minutes had gone.
    private func smokeLabels() {
        for (pane, text) in [("shell-2", "B11, D15"), ("shell-3", "R6.45.1"), ("shell-5", "a label of forty characters, the longest")] {
            _ = bus.handle(path: "/label", token: tokens[pane], body: (try? JSONSerialization.data(withJSONObject: ["text": text])) ?? Data())
        }
        bus.now = { Date().addingTimeInterval(12 * 60) }
        bus.tick()
    }

    /// D15 (b): off with no switch; on with the owner's switch, over HTTP with the token file's token; off
    /// again when it goes, token file and all. It sends only to a pane that does not exist: nothing is typed.
    private func proveOutside() async {
        func status(_ token: String?) async -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/outside/send")!)
            request.httpMethod = "POST"
            if let token { request.setValue(token, forHTTPHeaderField: "X-Dojo-Outside-Token") }
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["pane": "no-such-pane", "text": "smoke"])
            request.timeoutInterval = 5
            guard let (_, response) = try? await URLSession.shared.data(for: request) else { return 0 }
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        func fail(_ why: String) -> Never {
            print("DOJO_SMOKE failed: the outside route \(why)")
            exit(1)
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: state.outsideTokenFile.path) || bus.outsideToken != nil { fail("is on with no switch") }
        if await status("anything") != 401 { fail("answers with no switch") }
        fm.createFile(atPath: state.outsideSwitch.path, contents: Data(), attributes: [.posixPermissions: 0o600])
        refreshOutside()
        guard let data = fm.contents(atPath: state.outsideTokenFile.path),
              let token = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["token"] as? String else {
            fail("wrote no token file with the switch there")
        }
        if await status(token) != 404 { fail("did not reach the bus with the token file's token") }
        if await status("wrong") != 401 { fail("took a wrong token") }
        try? fm.removeItem(at: state.outsideSwitch)
        refreshOutside()
        if fm.fileExists(atPath: state.outsideTokenFile.path) { fail("left its token file after the switch went") }
        if await status(token) != 401 { fail("still answers after the switch went") }
    }

    /// Quits as the app quits, then proves the next launch's offer: the panes outlive the quit, with their
    /// session, and the button brings them back. DOJO_SMOKE_SHOT_EMPTY=<file.png>: the empty window with it.
    private func endSmoke() async {
        let window = items.first?.view.window
        let names = items.map(\.name)
        let local = items.allSatisfy { bus.info($0.name)?.host.isEmpty == true }
        picking = false
        // A made-up id, on a pane that has had a turn.
        if local, let pane = names.first {
            smokeHooks(pane, [["hook_event_name": "UserPromptSubmit", "session_id": "11111111-2222-3333-4444-555555555555"]])
        }
        closeAll()
        // D15: a Dojo that quit leaves no live.json for a reader to take for running.
        if FileManager.default.fileExists(atPath: state.liveFile.path) {
            print("DOJO_SMOKE failed: live.json is still there after quitting")
            exit(1)
        }
        if local {
            roster.waiting = SavedPanes.load(state.panesFile)
            guard lastPanes.map(\.name) == names, lastPanes.contains(where: { $0.session != nil }) else {
                print("DOJO_SMOKE failed: after quitting, the list holds \(lastPanes.map(\.name)), not \(names), or no session")
                exit(1)
            }
            if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_EMPTY"], !shot.isEmpty {
                try? await Task.sleep(nanoseconds: 500_000_000)
                failIfSeen()
                write(shot: shot, of: window)
                try? await Task.sleep(nanoseconds: 600_000_000)
            }
            reopenLast()
            guard items.map(\.name) == names, lastPanes.isEmpty, problem.isEmpty else {
                print("DOJO_SMOKE failed: reopening gave \(items.map(\.name)), not \(names); \(problem)")
                exit(1)
            }
            closeAll()
            await smokeFreshHeader(in: window)
        }
        try? FileManager.default.removeItem(at: state.root)
        exit(0)
    }

    /// Two reopened agent panes, one with a session to resume: only the other says it started fresh.
    /// DOJO_SMOKE_SHOT_REOPENED=<file.png>: then reopen one pane with another failing, for the saved-pane controls.
    private func smokeFreshHeader(in window: NSWindow?) async {
        addPane(kind: .claude, host: "", name: "resumed", session: "11111111-2222-3333-4444-555555555555", reopened: true)
        addPane(kind: .claude, host: "", name: "fresh", reopened: true)
        try? await Task.sleep(nanoseconds: 500_000_000)
        let marked = items.filter(\.startedFresh).map(\.name)
        guard items.count == 2, marked == ["fresh"] else {
            print("DOJO_SMOKE failed: of \(items.map(\.name)) the header says started fresh on \(marked), not on fresh alone")
            exit(1)
        }
        if let shot = ProcessInfo.processInfo.environment["DOJO_SMOKE_SHOT_REOPENED"], !shot.isEmpty {
            closeAll()
            let missing = state.root.appendingPathComponent("unavailable-folder").path
            roster.waiting = SavedPanes.load(state.panesFile).map { pane in
                SavedPane(kind: pane.kind, host: pane.host,
                          directory: pane.name == "fresh" ? missing : pane.directory,
                          name: pane.name, unrestricted: pane.unrestricted, unattended: pane.unattended, session: pane.session,
                          coordinator: pane.coordinator, mayRead: pane.mayRead)
            }
            reopenLast()
            guard items.map(\.name) == ["resumed"], lastPanes.map(\.name) == ["fresh"] else {
                print("DOJO_SMOKE failed: partial reopen did not retain the unopened pane")
                exit(1)
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
            failIfSeen()
            write(shot: shot, of: window)
            try? await Task.sleep(nanoseconds: 600_000_000)
        }
        closeAll()
    }

    /// The sixteen terminal colours, one to a line, and a relayed message, for the smoke's picture.
    private static let sample = "[from: shell-1] a relayed message\r\n" + ["black", "red", "green", "yellow", "blue", "magenta", "cyan", "white"].enumerated().map { i, colour in
        "\u{1b}[\(30 + i)m\(colour) MMMM\u{1b}[0m  \u{1b}[\(90 + i)mbright \(colour) MMMM\u{1b}[0m\r\n"
    }.joined() + "regular MMMM  \u{1b}[1mbold MMMM\u{1b}[0m  \u{1b}[3mitalic MMMM\u{1b}[0m  \u{1b}[2mdim MMMM\u{1b}[0m\r\n"

    /// Writes a window to a PNG, for the smoke's pictures: the window server's own image of it, title bar
    /// included, because the panes draw on the GPU and a view's cached drawing leaves them blank. An app
    /// needs no permission for its own windows. The window stays parked, and is only made opaque for this.
    /// D19: over a pane the pointer is Dojo's white I-beam, asked for the way AppKit asks (through the runtime).
    /// DOJO_SMOKE_POINTER=<file.png>: its picture at 2x, for a render of a pane with the pointer over it.
    private func checkPanePointer(_ view: NSView) {
        NSCursor.arrow.set()
        let moved = NSEvent.mouseEvent(with: .mouseMoved, location: NSPoint(x: 20, y: 20), modifierFlags: [], timestamp: 0,
                                       windowNumber: view.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        view.perform(#selector(NSView.cursorUpdate(with:)), with: moved)
        guard NSCursor.current === PanePointer.cursor, PanePointer.cursor !== NSCursor.iBeam else {
            print("DOJO_SMOKE failed: the pointer over a pane is not Dojo's I-beam")
            exit(1)
        }
        guard let file = ProcessInfo.processInfo.environment["DOJO_SMOKE_POINTER"], !file.isEmpty else { return }
        let cursor = PanePointer.cursor
        guard let rep = cursor.image.representations.compactMap({ $0 as? NSBitmapImageRep })
                .first(where: { $0.pixelsWide == Int(cursor.image.size.width) * 2 }),
              let png = rep.representation(using: .png, properties: [:]),
              (try? png.write(to: URL(fileURLWithPath: file))) != nil else {
            print("DOJO_SMOKE pointer failed: no 2x picture for \(file)")
            exit(1)
        }
        print("DOJO_SMOKE pointer: \(file) \(rep.pixelsWide)x\(rep.pixelsHigh), hot spot \(cursor.hotSpot.x),\(cursor.hotSpot.y)")
    }

    private func write(shot: String, of window: NSWindow?) {
        guard let window else {
            print("DOJO_SMOKE shot failed: no window for \(shot)")
            exit(1)
        }
        window.alphaValue = 1
        for item in items { item.view.drawMetalFrameNow() }
        CATransaction.flush()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            guard let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming, .bestResolution]),
                  let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]),
                  (try? png.write(to: URL(fileURLWithPath: shot))) != nil else {
                print("DOJO_SMOKE shot failed: the window server gave no picture for \(shot)")
                exit(1)
            }
            print("DOJO_SMOKE shot: \(shot) \(image.width)x\(image.height)")
        }
    }
}
