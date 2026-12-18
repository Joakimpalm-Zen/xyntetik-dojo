import BockaCore
import SwiftUI
import UniformTypeIdentifiers

// No @State in this app: in this SDK @State is a macro whose plugin ships only with Xcode, and this
// builds with the Command Line Tools. A small ObservableObject held by @StateObject does the same job.

final class TextForm: ObservableObject {
    @Published var text = ""
    @Published var second = ""
}

/// A card's height, read only when a drag is over it, so nothing needs to redraw when it changes.
final class HeightBox: ObservableObject {
    var height: CGFloat = 30
}

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.hasStore {
                planView
            } else {
                WelcomeView()
            }
        }
        .overlay {
            if model.paletteOpen { CommandPalette() }
        }
        .background(PlanWindowReader(model: model))
        .modifier(Sheets())
    }

    /// Which plan this is, under the sidebar. Where it is stored comes up on hover.
    private var storePathFooter: some View {
        Text(model.footerName).font(Theme.caption).fontWeight(.semibold).lineLimit(1)
            .foregroundStyle(Color(Theme.muted))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .contentShape(Rectangle())
            .help(model.footerPath)
    }

    private var planView: some View {
        VStack(spacing: 0) {
            // In another app's window the controls are the plan's own bar: the toolbar is the app's.
            if model.isHosted { HostBar() }
            NavigationSplitView(columnVisibility: $model.columnVisibility) {
                SidebarView().navigationSplitViewColumnWidth(min: 190, ideal: 220)
                    .safeAreaInset(edge: .bottom, spacing: 0) { storePathFooter.background(Paper(density: 0.6)) }
                    // the switch the split view would put into the app's toolbar by itself
                    .inOwnWindow(!model.isHosted, else: { $0.toolbar(removing: .sidebarToggle) }) { $0 }
            } content: {
                Group {
                    if model.sidebarLists.projects.isEmpty {
                        NoProjectsView()
                    } else if let note = model.selectedNote, !model.isSearching {
                        NoteView(note: note)
                    } else if model.sidebar == .ready, !model.isSearching {
                        ReadyView()
                    } else if model.sidebar == .inProgress, !model.isSearching {
                        InProgressView()
                    } else if model.sidebar == .needsYou, !model.isSearching {
                        NeedsYouView()
                    } else {
                        OutlineView()
                    }
                }
                .clipped()
                .background(Paper().ignoresSafeArea())
                .overlay(alignment: .leading) { paneRule.ignoresSafeArea() }
                .navigationSplitViewColumnWidth(min: 420, ideal: 620)
                .inOwnWindow(!model.isHosted) {
                    $0.toolbar {
                        // The leading place is the one that lands over this column; any other goes over the detail pane.
                        ToolbarItem(placement: .navigation) { ListControls() }
                    }
                }
            } detail: {
                Group {
                    if let id = model.selectedItem, let item = model.store.item(id) {
                        DetailView(form: model.form(for: id), item: item).id(id)
                    } else {
                        OverviewPane()
                    }
                }
                .frame(minWidth: 240) // room for the brand even when the divider is dragged
                .clipped()
                .inOwnWindow(!model.isHosted) { $0.toolbar { titleToolbar } }
                .background(Paper(tone: Theme.paper, density: 0.6).ignoresSafeArea())
                .overlay(alignment: .leading) { paneRule.ignoresSafeArea() }
                .background(GeometryReader { place in
                    Color.clear.onChange(of: place.frame(in: .global), initial: true) { _, frame in model.detailPaneFrame = frame }
                })
            }
            // The window carries the app's name, as it reads in the Dock and Window menus. The plan's
            // own name and folder are under the sidebar. Another app's window keeps that app's name.
            .inOwnWindow(!model.isHosted) {
                $0.navigationTitle("Xyntetik Bocka")
                    .toolbar {
                        if #available(macOS 26.0, *) {
                            // Keep the sidebar toggle at the sidebar's edge.
                            ToolbarSpacer(.flexible)
                        }
                    }
            }
            ConflictLine()
            StatusLine()
        }
    }

    private var paneRule: some View {
        Rectangle().fill(Color(Theme.rule)).frame(width: Theme.ruleWidth)
    }

    @ToolbarContentBuilder private var titleToolbar: some ToolbarContent {
        if #available(macOS 26.0, *) {
            titleItem.sharedBackgroundVisibility(.hidden)
        } else {
            titleItem
        }
    }

    /// The shared mark and name belong to the detail pane, clear of its divider.
    private var titleItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            HStack(spacing: 8) {
                BockaMark().frame(width: 20, height: 20).accessibilityHidden(true)
                Text("Xyntetik Bocka")
                    .font(Theme.title)
                    .foregroundStyle(Color(Theme.brand))
            }
            .fixedSize()
            .onAppear { model.titleItemShown = true }
        }
    }
}

/// The detail pane with nothing selected: what changed since the last look, and what waits on you.
struct OverviewPane: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let overview = model.overview
        let requests = model.requests
        Group {
            if overview.changes.isEmpty, requests.isEmpty {
                EmptyPane(text: "Nothing new, and nothing waits on you")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if !requests.isEmpty { waiting(requests) }
                        changes(overview)
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear { model.overviewDrawn = true }
    }

    private func waiting(_ requests: [OwnerRequest]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Waiting on you (\(requests.count))").font(Theme.heading)
                Spacer()
                Button("Show all") { model.sidebar = .needsYou }.buttonStyle(.quiet)
            }
            .padding(.bottom, 4)
            ForEach(requests.prefix(Overview.shownRequests)) { request in
                row(request.item.id, request.item.title, request.kind.rawValue)
            }
        }
    }

    private func changes(_ overview: Overview) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(heading).font(Theme.heading)
                Spacer()
                if !overview.changes.isEmpty {
                    Button("Mark as seen") { model.markSeen() }.buttonStyle(.quiet)
                }
            }
            .padding(.bottom, 4)
            if overview.changes.isEmpty { Text("Nothing has changed.").foregroundStyle(Color(Theme.muted)) }
            ForEach(overview.changes) { change in
                row(change.id, change.title, "\(change.actor) \(change.operation)\(change.count > 1 ? " +\(change.count - 1)" : ""), \(shortTime(change.time))")
            }
            if overview.more > 0 {
                Text("\(overview.more) more").font(Theme.caption).foregroundStyle(Color(Theme.muted)).padding(.top, 4)
            }
        }
    }

    private var heading: String {
        model.lastLook.map { "Since you last looked, \(shortTime($0))" } ?? "Latest changes"
    }

    private func shortTime(_ time: String) -> String {
        String(time.dropFirst(5).prefix(11)).replacingOccurrences(of: "T", with: " ")
    }

    private func row(_ id: String, _ title: String, _ note: String) -> some View {
        Button { model.jump(to: id) } label: {
            HStack(spacing: 6) {
                Text(id).font(Theme.mono).foregroundStyle(Color(Theme.muted))
                Text(title).lineLimit(1)
                Spacer(minLength: 8)
                Text(note).font(Theme.caption).foregroundStyle(Color(Theme.muted)).lineLimit(1)
            }
            .modifier(FlatRow())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Cmd-K: run any action, or go to any item or note, from one field.
struct CommandPalette: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        let entries = model.paletteEntries
        ZStack(alignment: .top) {
            Color(Theme.ink).opacity(0.12)
                .contentShape(Rectangle())
                .onTapGesture { model.closePalette() }
            VStack(alignment: .leading, spacing: 0) {
                TextField("Type an action, an ID or some text", text: $model.paletteQuery)
                    .textFieldStyle(.plain)
                    .font(Theme.title)
                    .focused($focused)
                    .onAppear { focused = true }
                    .padding(12)
                Rectangle().fill(Color(Theme.line)).frame(height: 1)
                if entries.isEmpty {
                    Text("Nothing found").foregroundStyle(Color(Theme.muted)).padding(12)
                }
                ForEach(Array(entries.enumerated()), id: \.element.id) { index, entry in
                    row(entry, marked: index == model.paletteIndex)
                }
            }
            .padding(.bottom, 6)
            .frame(width: 560)
            .background(Color(Theme.surface), in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.rule)))
            .padding(.top, 70)
        }
        .onAppear { model.paletteDrawn = true }
    }

    private func row(_ entry: PaletteEntry, marked: Bool) -> some View {
        Button { model.runPalette(entry) } label: {
            HStack(spacing: 6) {
                if let detail = entry.detail { Text(detail).font(Theme.mono).foregroundStyle(Color(Theme.muted)) }
                Text(entry.title).lineLimit(1)
                Spacer(minLength: 8)
                if let key = entry.key { Text(key).font(Theme.monoCaption).foregroundStyle(Color(Theme.muted)) }
            }
            .modifier(FlatRow(selected: marked))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
    }
}

/// What acts on the list, over the list: the search, Show closed and the new item.
extension View {
    /// `change` in Bocka's own window, and `other` (nothing, when it is left out) where the plan is a
    /// part of another app's window. Which of the two a model is never changes, so the view keeps
    /// its identity.
    @ViewBuilder func inOwnWindow<Own: View, Other: View>(_ own: Bool, else other: (Self) -> Other,
                                                         _ change: (Self) -> Own) -> some View {
        if own { change(self) } else { other(self) }
    }

    @ViewBuilder func inOwnWindow<Own: View>(_ own: Bool, _ change: (Self) -> Own) -> some View {
        if own { change(self) } else { self }
    }
}

/// The plan's controls as a bar of its own above the plan, for a part of another app's window: the
/// sidebar's switch, the search field and the new-item button. In Bocka's own window they are in the
/// window's toolbar; another app's toolbar is that app's, and a window may have none.
struct HostBar: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: 6) {
            Button {
                model.columnVisibility = model.columnVisibility == .all ? .doubleColumn : .all
            } label: {
                Label("Sidebar", systemImage: "sidebar.left").labelStyle(.iconOnly)
            }
            .buttonStyle(.plain)
            .help("Show or hide the sidebar")
            ListControls()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Paper(density: 0.6))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.rule)).frame(height: Theme.ruleWidth) }
    }
}

struct ListControls: View {
    @EnvironmentObject private var model: AppModel
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Image(systemName: "magnifyingglass").foregroundStyle(Color(Theme.muted))
                TextField("ID, title or text", text: $model.query)
                    .textFieldStyle(.plain)
                    .focused($focused)
                    .onExitCommand { model.query = "" }
                    .onChange(of: model.searchFocus) { _, _ in focused = true }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color(Theme.muted))
                        .help("Clear the search")
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color(Theme.paper), in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.line)))
            .frame(minWidth: 140, idealWidth: 240, maxWidth: 320)
            .padding(.leading, 8)
            if model.isEditable {
                Button {
                    if let parent = model.newItemParent { model.prompt = .newItem(parent: parent) }
                } label: {
                    Label("New item", systemImage: "plus").labelStyle(.iconOnly)
                }
                .buttonStyle(.plain)
                .help(model.isHosted ? "New item" : "New item (Cmd-N)")
                .disabled(model.newItemParent == nil)
            }
        }
        .background(GeometryReader { place in
            Color.clear.onChange(of: place.frame(in: .global), initial: true) { _, frame in model.listControlsFrame = frame }
        })
    }
}

/// The two sheets. AppKit pulls a window onto a screen to show a sheet, so a run with no person
/// draws them inside the window instead.
struct Sheets: ViewModifier {
    @EnvironmentObject private var model: AppModel

    func body(content: Content) -> some View {
        if Headless.isRequested {
            content.overlay {
                if let prompt = model.prompt { PromptSheet(prompt: prompt).background(Color(Theme.surface)) }
                if model.importing { ImportSheet().background(Color(Theme.surface)) }
            }
        } else {
            // A sheet is a window of its own: in another app it does not take the plan's light look
            // from the plan's view, and sets it on itself.
            content
                .sheet(item: $model.prompt) { PromptSheet(prompt: $0).background(LightWindow(model: model)) }
                .sheet(isPresented: $model.importing) { ImportSheet().background(LightWindow(model: model)) }
        }
    }
}

struct NoProjectsView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 10) {
            BockaMark().frame(width: 40, height: 40).opacity(0.6)
            Text("No projects yet").font(Theme.heading)
            Text("A project holds the segments, stories and tasks of one piece of work.")
                .font(Theme.body)
                .foregroundStyle(Color(Theme.muted))
            if model.isEditable { Button("New Project...") { model.prompt = .newProject }.buttonStyle(.primary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What the app opens on with no folder: three ways to get one.
struct WelcomeView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 24) {
            VStack(spacing: 8) {
                BockaMark().frame(width: 96, height: 96)
                Wordmark(size: 26)
                Text("Bocka")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(Color(Theme.muted))
                Text("Your plan lives in a folder you choose. Pick one that is backed up, such as a folder in OneDrive.")
                    .foregroundStyle(Color(Theme.muted))
                    .multilineTextAlignment(.center)
            }
            // A plan on another machine is on its way: how far, and nothing else to choose meanwhile.
            if let fetching = model.fetchLine {
                Text(fetching).foregroundStyle(Color(Theme.muted)).frame(width: 420).multilineTextAlignment(.center)
            }
            VStack(spacing: 10) {
                choice("Open a plan folder", "A folder that already holds a plan.", "folder", action: model.chooseFolder)
                choice("Create a new plan", "Starts empty, in an empty folder.", "plus.rectangle.on.folder", action: model.createPlan)
                choice("Import a plan file", "Makes a plan from a Markdown plan file.", "square.and.arrow.down") { model.importing = true }
                choice("Open a plan on another machine", "A plan folder that another machine holds, over ssh.", "network") { model.prompt = .remotePlan }
            }
            .frame(width: 420)
            .opacity(model.fetchLine == nil ? 1 : 0)
            .disabled(model.fetchLine != nil)
            if !model.recent.isEmpty, model.fetchLine == nil {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Recent").foregroundStyle(Color(Theme.muted))
                    ForEach(model.recent, id: \.self) { url in
                        Button(url.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")) { model.open(url, remember: true) }
                            .buttonStyle(.textLink)
                            .lineLimit(1)
                    }
                }
                .frame(width: 420, alignment: .leading)
            }
            if let message = model.message {
                Text(message).foregroundStyle(Color(Theme.coralInk)).frame(width: 420).multilineTextAlignment(.center)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Paper())
    }

    private func choice(_ title: String, _ detail: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol).font(Theme.title).frame(width: 32)
                VStack(alignment: .leading) {
                    Text(title).fontWeight(.medium)
                    Text(detail).font(Theme.caption).foregroundStyle(Color(Theme.muted))
                }
                Spacer()
            }
            .padding(10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(Color(Theme.paper), in: RoundedRectangle(cornerRadius: Theme.corner))
        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.line)))
    }
}

final class ImportForm: ObservableObject {
    @Published var plan: URL?
    @Published var archive: URL?
    @Published var destination: URL?
    @Published var outcome: [String] = []
    @Published var failure: String?
    @Published var passed = false
}

/// The plan file, its archive if there is one, and an empty folder; then the result, then Open.
struct ImportSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = ImportForm()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import a plan file").font(Theme.heading)
            row("Plan file", form.plan) { form.plan = model.pickPlanFile() ?? form.plan }
            row("Archive folder (optional)", form.archive) { form.archive = model.pickArchive() ?? form.archive }
            row("Empty destination folder", form.destination) { form.destination = model.pickDestination() ?? form.destination }
            ForEach(form.outcome, id: \.self) { Text($0).font(Theme.caption).textSelection(.enabled) }
            if let failure = form.failure { Text(failure).font(Theme.caption).foregroundStyle(Color(Theme.coralInk)) }
            HStack {
                Spacer()
                Button(form.passed ? "Close" : "Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.quiet)
                if form.passed {
                    Button("Open the plan") {
                        dismiss()
                        if let url = form.destination { model.open(url, remember: true) }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.primary)
                } else {
                    Button("Import", action: run).keyboardShortcut(.defaultAction).buttonStyle(.primary).disabled(form.plan == nil || form.destination == nil)
                }
            }
        }
        .padding(16)
        .frame(width: 520)
    }

    private func row(_ label: String, _ url: URL?, choose: @escaping () -> Void) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(label)
                Text(url?.path ?? "Not chosen").font(Theme.caption).foregroundStyle(Color(Theme.muted)).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            Button("Choose...", action: choose).buttonStyle(.quiet).disabled(form.passed)
        }
    }

    private func run() {
        guard let plan = form.plan, let destination = form.destination else { return }
        form.failure = nil
        do {
            let outcome = try ImportOutcome.run(plan: plan, archive: form.archive, out: destination, readOnly: false, requireEmpty: true)
            form.outcome = outcome.summary
            form.passed = outcome.accounting.passed
            if !outcome.accounting.passed { form.failure = "The spans do not reproduce the source. Read the report before using this plan." }
        } catch {
            form.failure = "\(error)"
        }
    }
}

/// A warning, not an error: the plan stays editable while a person merges the copies.
struct ConflictLine: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let banner = model.conflictBanner {
            HStack {
                Text(banner).font(Theme.caption).lineLimit(1).foregroundStyle(Color(Theme.ink)).help(banner)
                Spacer()
                Button("Show in Finder") { model.showFirstConflict() }.buttonStyle(.quiet)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Color(Theme.coral))
        }
    }
}

/// The quiet line at the bottom: why the store is read-only, else the last refusal, else the trial
/// reminder.
struct StatusLine: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        if let busy = model.busyLine {
            line(busy).foregroundStyle(Color(Theme.muted)).help(busy)
        } else if let reason = model.planBanner {
            line(reason).foregroundStyle(Color(Theme.coralInk)).help(reason)
        } else if let message = model.message {
            line(message).foregroundStyle(Color(Theme.coralInk))
        } else if let notice = model.notice {
            line(notice).foregroundStyle(Color(Theme.ink))
        } else if model.store.isTrial {
            line("Trial copy. Changes here do not reach your plan.").foregroundStyle(Color(Theme.muted))
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(Theme.caption)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .background(Paper(tone: Theme.surface, density: 0.6))
            .overlay(alignment: .top) { Rectangle().fill(Color(Theme.line)).frame(height: 1) }
    }
}

struct PromptSheet: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @StateObject private var form = TextForm()
    let prompt: Prompt

    private var labels: (title: String, field: String, action: String) {
        switch prompt {
        case .statusNote(let id, let status):
            return ("\(id): \(status.rawValue)", status == .partial ? "The open remainder" : "The reason or reopen trigger", "Set")
        case .newItem(let parent):
            return ("New item under \(parent)", "Title", "Create")
        case .moveTo(let id):
            return ("Move \(id) to...", "Parent ID", "Move")
        case .hold(let id):
            return ("Put \(id) on hold", "The reason", "Hold")
        case .answer(let id):
            return ("Answer \(id)", model.store.item(id)?.ownerDecision ?? "Your answer", "Answer")
        case .discuss(let id):
            return ("Discuss \(id)", "A comment, if you have one", "Discuss")
        case .problem(let id):
            return ("Problem with \(id)", "What went wrong", "Report")
        case .newProject:
            return ("New project", "ID: 1 to 3 capital letters", "Create")
        case .remotePlan:
            return ("Open a plan on another machine", "ssh://user@host/path/to/plan", "Open")
        }
    }

    private var asksForTitle: Bool {
        if case .newProject = prompt { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(labels.title).font(Theme.heading)
            TextField(labels.field, text: $form.text).frame(width: 380).onSubmit(submit)
                .onAppear { form.text = model.prefill(prompt) }
            if asksForTitle { TextField("Title", text: $form.second).frame(width: 380).onSubmit(submit) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.quiet)
                Button(labels.action, action: submit).keyboardShortcut(.defaultAction).buttonStyle(.primary)
            }
        }
        .padding(16)
    }

    private func submit() {
        dismiss()
        model.answer(prompt, with: form.text, second: form.second)
    }
}

/// Rows of its own and not a List, whose selection is the system's accent colour.
struct SidebarView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        // The bar's height by hand: left to itself a sidebar's scroll view counts the bar twice.
        VStack(spacing: 0) {
            Color.clear.frame(height: 44)
            rows.clipped()
        }
        .ignoresSafeArea(.container, edges: .top)
        .background(Paper().ignoresSafeArea())
    }

    private var rows: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                list("Ready", "checkmark.circle", model.ready.priority.count + model.ready.reviewed.count, .ready)
                list("In progress", "hammer", model.claims.count, .inProgress)
                list("Needs you", "person.crop.circle", model.requests.count, .needsYou)
                HStack {
                    header("Projects")
                    Spacer()
                    if model.isEditable {
                        Button { model.prompt = .newProject } label: { Image(systemName: "plus") }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(Theme.tealInk))
                            .help("New project")
                            .padding(.top, 12)
                    }
                }
                ForEach(model.sidebarLists.projects, id: \.id) { project in
                    let count = model.sidebarLists.totals(for: project.id)
                    SidebarRow(entry: .project(project.id)) {
                        Text(project.title)
                        Spacer()
                        counter(count.open)
                    }
                    .help("Reviewed \(count.reviewed) of \(count.total)")
                    .onDrop(of: [.text], isTargeted: nil) { providers in
                        guard let dragged = model.dragging, let provider = providers.first else { return false }
                        readPayload(of: provider) { model.drop(dragged, on: project.id, zone: .into, payload: $0) }
                        return true
                    }
                }
                // The completed mirror of the project list, each with its done count
                let finished = model.sidebarLists.projects.filter { model.sidebarLists.totals(for: $0.id).closed > 0 }
                if !finished.isEmpty {
                    header("Completed")
                    ForEach(finished, id: \.id) { project in
                        SidebarRow(entry: .completed(project.id)) {
                            Text(project.title)
                            Spacer()
                            counter(model.sidebarLists.totals(for: project.id).done)
                        }
                        .help("\(model.sidebarLists.totals(for: project.id).done) done of "
                              + "\(model.sidebarLists.totals(for: project.id).closed) closed (declined, deferred and killed show by status)")
                    }
                }
                if !model.store.notes.isEmpty {
                    notesHeader
                    ForEach(model.sidebarNotes, id: \.name) { note in
                        SidebarRow(entry: .note(note.name)) {
                            Text(note.title).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .help(note.title)
                    }
                }
            }
            .padding(8)
        }
    }

    /// The titles are long and many, so the section stays shut until it is wanted.
    private var notesHeader: some View {
        Button { model.notesOpen.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: model.notesOpen ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .frame(width: 10)
                Text("Notes").fontWeight(.semibold)
                Text("\(model.store.notes.count)").monospacedDigit()
                Spacer()
            }
            .font(Theme.caption)
            .foregroundStyle(Color(Theme.muted))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, 12)
        .padding(.horizontal, 8)
        .help(model.notesOpen ? "Hide the notes" : "Show the notes")
    }

    private func header(_ title: String) -> some View {
        Text(title).font(Theme.caption).fontWeight(.semibold).foregroundStyle(Color(Theme.muted))
            .padding(.top, 12)
            .padding(.horizontal, 8)
    }

    private func counter(_ count: Int) -> some View {
        Text("\(count)").foregroundStyle(Color(Theme.muted)).monospacedDigit()
    }

    private func list(_ title: String, _ symbol: String, _ count: Int, _ entry: SidebarEntry) -> some View {
        SidebarRow(entry: entry) {
            Image(systemName: symbol).foregroundStyle(Color(Theme.tealInk)).frame(width: 18)
            Text(title)
            Spacer()
            counter(count)
        }
    }
}

/// A row as Dojo's tab: the selected one lifted on the lightest paper with a teal line along its foot.
struct SidebarRow<Content: View>: View {
    @EnvironmentObject private var model: AppModel
    let entry: SidebarEntry
    @ViewBuilder let content: () -> Content

    var body: some View {
        let selected = model.sidebar == entry
        let shape = RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
        Button { model.sidebar = entry } label: {
            HStack(spacing: 6, content: content)
                .font(Theme.body)
                .foregroundStyle(Color(Theme.ink))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(selected ? Color(Theme.paper) : Color.clear))
                .overlay(shape.stroke(selected ? Color(Theme.rule) : Color.clear, lineWidth: 1))
                .overlay(alignment: .bottom) {
                    if selected { Capsule().fill(Color(Theme.teal)).frame(height: 2).padding(.horizontal, 8).padding(.bottom, 1) }
                }
                .contentShape(shape)
        }
        .buttonStyle(.plain)
    }
}

/// What can be picked up now: the owner's priority queue in its order, then in plan order the
/// reviewed, then the rest, each by project.
struct ReadyView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let list = model.ready
        ScrollView {
            LazyVStack(alignment: .leading, spacing: FlatRow.spacing) {
                if !list.priority.isEmpty {
                    Text("Priority (\(list.priority.count))").font(Theme.heading).padding(.top, 8)
                    ForEach(list.priority) { entry in ListCard(item: entry.item, note: mentions(entry)) }
                }
                group("Reviewed (\(list.reviewed.count))", model.reviewedGroups)
                group("\(ReadyList.notReviewedWarning) (\(list.notReviewed.count))", model.unreviewedGroups)
            }
            .padding(12)
        }
        .backToOverview(model)
        .overlay {
            if list.count == 0 { EmptyPane(text: "Nothing is ready") }
        }
    }

    @ViewBuilder private func group(_ title: String, _ entries: [AppModel.ReadyGroup]) -> some View {
        if !entries.isEmpty {
            Text(title).font(Theme.heading).padding(.top, 8)
            ForEach(entries) { part in
                Text(model.store.item(part.project)?.title ?? part.project).font(Theme.body).foregroundStyle(Color(Theme.muted)).padding(.top, 6)
                ForEach(part.entries) { entry in ListCard(item: entry.item, note: mentions(entry)) }
            }
        }
    }

    private func mentions(_ entry: ReadyEntry) -> String? {
        entry.openMentions.isEmpty ? nil : "Open mentions: \(entry.openMentions.joined(separator: ", "))"
    }

}

/// What someone has claimed, grouped by who.
struct InProgressView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let claims = model.claims
        let names = Set(claims.compactMap(\.claimedBy)).sorted()
        ScrollView {
            LazyVStack(alignment: .leading, spacing: FlatRow.spacing) {
                ForEach(names, id: \.self) { name in
                    let own = claims.filter { $0.claimedBy == name }
                    Text("\(name) (\(own.count))").font(Theme.heading).padding(.top, 8)
                    ForEach(own, id: \.id) { item in
                        ListCard(item: item, note: note(item), second: blocked(item), inPlace: true, live: model.liveStatus(item))
                    }
                }
            }
            .padding(12)
        }
        .backToOverview(model)
        .overlay {
            if claims.isEmpty { EmptyPane(text: "Nothing is in progress") }
        }
    }

    private func note(_ item: Item) -> String { "Since \(item.claimed ?? "an unknown date")" }

    /// A claim outlives a hold or an owner field, so the card says when the work cannot go on.
    private func blocked(_ item: Item) -> String? {
        let readiness = model.store.readiness(of: item)
        return readiness.state == .inProgress ? nil : "Not workable: \(readiness.reason)"
    }
}

/// What only the owner can settle, with the question or the action on the card.
struct NeedsYouView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        let groups = model.decisions
        ScrollView {
            LazyVStack(alignment: .leading, spacing: FlatRow.spacing) {
                ForEach(groups) { group in
                    header(group)
                    ForEach(group.entries) { DecisionRow(entry: $0) }
                }
            }
            .padding(12)
        }
        .backToOverview(model)
        .overlay {
            if groups.isEmpty { EmptyPane(text: "Nothing needs you") }
        }
    }

    private func header(_ group: DecisionGroup) -> some View {
        HStack(spacing: 6) {
            if group.id != DecisionQueue.discussID { Text(group.id).font(Theme.mono).foregroundStyle(Color(Theme.muted)) }
            Text(group.title).font(Theme.heading).lineLimit(1)
            Text("\(group.entries.count)").foregroundStyle(Color(Theme.muted)).monospacedDigit()
            Spacer(minLength: 8)
            if group.unblocks > 0 {
                Text("unblocks \(group.unblocks)").font(Theme.caption).foregroundStyle(Color(Theme.muted)).monospacedDigit()
            }
        }
        .padding(.horizontal, 8)
        .padding(.top, 12)
        .padding(.bottom, 2)
    }
}

/// One request: the question, what waits on it, and how to answer it where it is.
struct DecisionRow: View {
    @EnvironmentObject private var model: AppModel
    let entry: DecisionEntry

    private var request: OwnerRequest { entry.request }

    var body: some View {
        let also = request.alsoWaiting.map { "Also \($0.reason)" }
        VStack(alignment: .leading, spacing: 0) {
            ListCard(item: request.item, note: request.text, second: second(also),
                     tag: request.kind == .marker ? "marked" : request.kind.rawValue)
            if request.kind == .decision || request.kind == .action {
                // The item's newest picture beside its answers or its Done, so the owner sees what is asked about;
                // under them when the list is too narrow for both side by side
                let pictures = (model.store.item(request.item.id) ?? request.item).pictures
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 16) {
                        answers.fixedSize(horizontal: true, vertical: false)
                        newestPicture(pictures)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        answers
                        newestPicture(pictures)
                    }
                }
                .padding(.leading, 30).padding(.bottom, 6)
            }
        }
    }

    @ViewBuilder private var answers: some View {
        if request.kind == .decision { AnswerButtons(item: request.item) } else { ActionButtons(item: request.item) }
    }

    @ViewBuilder private func newestPicture(_ pictures: [Pictures.Line]) -> some View {
        if let newest = pictures.last {
            VStack(alignment: .leading, spacing: 2) {
                PictureView(line: newest, size: .thumbnail)
                if pictures.count > 1 {
                    Text("+\(pictures.count - 1) more in the item").font(Theme.caption).foregroundStyle(Color(Theme.muted))
                }
            }
            .frame(width: PictureView.Size.thumbnail.maxWidth, alignment: .leading)
        }
    }

    private func second(_ also: String?) -> String? {
        let waiting = entry.unblocks > 0 ? "Unblocks \(entry.unblocks)" : nil
        let parts = [waiting, also].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }
}

/// The picklist: the answers, the recommended one first, then free text, and Discuss last of all.
/// Each answer is a whole row to click; the recommended one is filled teal. A Discuss answer is a link,
/// as is the Discuss... under the rows, because neither settles anything.
struct AnswerButtons: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if item.lacksOptions { Tag(text: "no options yet", tone: .blocked) }
            if let said = item.discussion {
                Text("You asked to discuss on \(said.date)\(said.comment.map { ": \($0)" } ?? "")")
                    .font(Theme.caption).foregroundStyle(Color(Theme.ink))
            }
            ForEach(item.picklist) { row in
                let answer: () -> Void = { _ = model.perform { try $0.answerDecision(item.id, row.label) } }
                if row.isDiscuss {
                    Button(row.label, action: answer)
                        .buttonStyle(.textLink)
                        .disabled(!model.isEditable)
                        .help(row.why ?? "Answer \(row.label)")
                } else {
                    AnswerRow(row: row, action: answer).disabled(!model.isEditable)
                }
            }
            if model.isEditable {
                HStack(spacing: 12) {
                    Button("Answer...") { model.prompt = .answer(id: item.id) }.buttonStyle(.quiet)
                    Button("Discuss...") { model.prompt = .discuss(id: item.id) }.buttonStyle(.textLink)
                }
            }
        }
    }
}

extension PicklistRow {
    /// An answer that only asks to talk: it is shown as a link, not as a row.
    var isDiscuss: Bool { label.lowercased().hasPrefix("discuss") }
}

/// One answer as one clickable row: the answer in bold, the reason under it, Recommended in the corner.
/// The recommended row is filled teal; the others are quiet paper with a hairline.
struct AnswerRow: View {
    static let maxWidth: CGFloat = 460
    let row: PicklistRow
    let action: () -> Void

    var body: some View {
        let strong = row.recommended
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(row.label).font(Theme.body.weight(.semibold))
                    .foregroundStyle(strong ? Color(FlatLook.onTeal) : Color(Theme.ink))
                if let why = row.why {
                    Text(why).font(Theme.caption)
                        .foregroundStyle(strong ? Color(FlatLook.onTeal).opacity(0.85) : Color(Theme.muted))
                }
            }
            .padding(.trailing, strong ? 96 : 0)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, FlatLook.paddingH).padding(.vertical, 6)
            .overlay(alignment: .topTrailing) {
                if strong {
                    Text("Recommended").font(Theme.caption).foregroundStyle(Color(FlatLook.onTeal))
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color(FlatLook.onTeal).opacity(0.18), in: Capsule())
                        .padding(6)
                }
            }
            .background(strong ? Color(Theme.tealInk) : Color(Theme.paper), in: shape)
            .overlay(shape.strokeBorder(strong ? Color.clear : Color(Theme.line), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(RowPress(strong: strong))
        .frame(maxWidth: AnswerRow.maxWidth, alignment: .leading)
        // VoiceOver reads the button as the answer, then whether it is the recommended one, then the
        // reason. On the button itself: a new element in its place would not carry the press.
        .accessibilityLabel(row.label)
        .accessibilityValue(strong ? "Recommended" : "")
        .accessibilityHint(row.why ?? "")
        .help(row.why.map { "Answer \(row.label): \($0)" } ?? "Answer \(row.label)")
    }
}

/// A row's pointer, press and disabled states, with its look drawn by the row itself: under the pointer
/// the filled row lightens and a quiet row's hairline darkens, as the flat buttons do.
private struct RowPress: ButtonStyle {
    let strong: Bool

    func makeBody(configuration: Configuration) -> some View {
        RowPressBody(strong: strong, label: configuration.label, pressed: configuration.isPressed)
    }
}

private struct RowPressBody<Label: View>: View {
    let strong: Bool
    let label: Label
    let pressed: Bool
    @Environment(\.isEnabled) private var isEnabled
    @StateObject private var pointer = HoverBox()

    var body: some View {
        let over = pointer.isOver && isEnabled
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        label
            .overlay(shape.fill(Color.white.opacity(strong && over ? FlatLook.hoverLift : 0)))
            .overlay(shape.strokeBorder(Color(Theme.rule), lineWidth: 1).opacity(!strong && over ? 1 : 0))
            .opacity((pressed ? FlatLook.pressedOpacity : 1) * (isEnabled ? 1 : FlatLook.disabledOpacity))
            .onHover { pointer.isOver = $0 }
    }
}

/// What the owner says about something only they could do: it is done, or it did not work.
struct ActionButtons: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        if model.isEditable, item.ownerAction != nil {
            HStack(spacing: 12) {
                Button("Done") { model.perform { try $0.confirmAction(item.id) } }
                    .buttonStyle(.primary)
                    .help("You did it and it is right: closes \(item.id)")
                Button("Problem...") { model.prompt = .problem(id: item.id) }
                    .buttonStyle(.textLink)
                    .help("It did not work: say what went wrong, and the item goes back to the agents")
            }
        }
    }
}

/// What lies behind a row. Nothing at rest: the rows stand on the paper of the pane, and the eye
/// follows the text, so a border round each one only adds noise.
enum RowGround: Equatable {
    case none, hover, selected

    static func pick(selected: Bool, hovered: Bool) -> RowGround {
        selected ? .selected : hovered ? .hover : .none
    }

    var color: Color {
        switch self {
        case .none: return .clear
        case .hover: return Color(Theme.paper)
        case .selected: return Color(Theme.teal).opacity(Theme.selectedWash)
        }
    }
}

final class HoverBox: ObservableObject {
    @Published var isOver = false
}

/// A row of a list: flat, with a ground only under the pointer or the selection.
struct FlatRow: ViewModifier {
    /// The rows touch, and their padding is the gap.
    static let spacing: CGFloat = 0

    var selected = false
    @StateObject private var pointer = HoverBox()

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(RowGround.pick(selected: selected, hovered: pointer.isOver).color, in: RoundedRectangle(cornerRadius: Theme.corner))
            .onHover { pointer.isOver = $0 }
    }
}

/// An item in a list that is not its outline. A click goes to it in its project, or, with
/// `inPlace` (In progress), opens it beside the list without leaving it.
struct ListCard: View {
    @EnvironmentObject private var model: AppModel
    let item: Item
    let note: String?
    var second: String?
    var tag: String?
    var inPlace = false
    /// The claim's pane as Dojo sees it now, on In progress.
    var live: LiveStatus?

    var body: some View {
        // A lazy list can retain this row's Item snapshot across a handoff.
        // Keep its identity, but read its displayed fields from the current store.
        let item = model.store.item(self.item.id) ?? self.item
        // A queued item says its place wherever its card is listed, in the card's own note line
        let note = [model.queuePlace(item.id).map { "Priority \($0.place)" }, self.note].compactMap { $0 }.joined(separator: "; ")
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                StatusGlyph(status: item.status)
                Text(item.id).font(Theme.mono).foregroundStyle(Color(Theme.muted))
                Text(item.title).lineLimit(1)
                Spacer(minLength: 8)
                if let name = item.claimedBy { Tag(text: name, tone: .claim) }
                if let tag { Tag(text: tag, tone: .owner) }
                if let size = item.size { Tag(text: size, tone: .neutral) }
            }
            if !note.isEmpty { Text(note).font(Theme.caption).foregroundStyle(Color(Theme.muted)).lineLimit(2).padding(.leading, 22) }
            if let second { Text(second).font(Theme.caption).foregroundStyle(Color(Theme.muted)).lineLimit(1).padding(.leading, 22) }
            if let live { LiveLine(live: live).padding(.leading, 22) }
        }
        .modifier(FlatRow(selected: inPlace && model.selectedItem == item.id))
        .contentShape(Rectangle())
        .onTapGesture { inPlace ? model.openInPlace(item.id) : model.jump(to: item.id) }
        .contextMenu {
            if inPlace { Button("Show in List") { model.jump(to: item.id) } }
            Button("Copy ID") { model.copyID(item.id) }
            PriorityMenu(item: item)
            HoldMenu(item: item)
        }
    }
}

/// A claim's pane in Dojo, with Dojo's own state colours: teal idle, blue working, coral waiting
/// on you. Coral words when it may have stopped with the item in hand: idle ten minutes or more, exited,
/// or closed.
struct LiveLine: View {
    let live: LiveStatus

    private var dot: NSColor {
        switch live.state {
        case "idle": return live.flagged ? Theme.coral : Theme.teal
        case "running": return Theme.blue
        case "prompt": return Theme.coral
        default: return Theme.muted
        }
    }

    var body: some View {
        HStack(spacing: 5) {
            if live.state == nil || live.state == "exited" {
                Circle().stroke(Color(dot), lineWidth: 1.2).frame(width: 7, height: 7)
            } else {
                Circle().fill(Color(dot)).frame(width: 7, height: 7)
            }
            Text(live.text).font(Theme.caption).foregroundStyle(Color(live.flagged ? Theme.coralInk : Theme.muted)).lineLimit(1)
        }
        .help(live.flagged ? "The pane holding this may have stopped: look at it in Dojo" : "Its pane in Dojo, as Dojo sees it now")
    }
}

/// The owner's priority queue on a card's context menu: add, move up or down, remove.
struct PriorityMenu: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        if model.isEditable, item.kind != .project, item.status.isOpen {
            if let spot = model.queuePlace(item.id) {
                Button("Move Up in Priority") { model.moveInQueue(item.id, up: true) }.disabled(spot.place == 1)
                Button("Move Down in Priority") { model.moveInQueue(item.id, up: false) }.disabled(spot.place == spot.of)
                Button("Remove from Priority") { model.setQueued(item.id, false) }
            } else {
                Button("Add to Priority") { model.setQueued(item.id, true) }
            }
        }
    }
}

/// The hold and claim commands on a card's context menu.
struct HoldMenu: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        if model.isEditable, item.kind != .project {
            Button("Put on hold...") { model.prompt = .hold(id: item.id) }
            if item.hold != nil {
                Button("Release hold") { model.perform { try $0.setHold(item.id, nil) } }
            }
            if item.claimedBy != nil {
                Button("Release") { model.release(item.id) }
            } else if model.store.readiness(of: item).isReady {
                Button("Claim") { model.claim(item.id) }
            }
        }
    }
}

/// Only single-line outline cards share a fixed pitch. Keep one screen of
/// cards and a few on either side while the scroll bar spans the whole plan.
private final class OutlinePosition: ObservableObject {
    @Published var first = 0
}

struct OutlineView: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var position = OutlinePosition()
    private let pitch: CGFloat = 26
    private enum Anchor: Hashable { case viewport }

    var body: some View {
        let rows = model.rows
        ScrollViewReader { proxy in
            GeometryReader { window in
                ScrollView {
                    if rows.count > 128 {
                        visibleCards(rows, height: window.size.height)
                    } else {
                        LazyVStack(alignment: .leading, spacing: FlatRow.spacing) {
                            ForEach(rows) { CardRow(row: $0) }
                        }
                        .padding(12)
                    }
                }
                .coordinateSpace(name: Anchor.viewport)
                .backToOverview(model)
                .overlay {
                    if rows.isEmpty {
                        EmptyPane(text: model.isSearching ? "No matches" : "No items")
                    }
                }
                .onChange(of: model.scrollTarget, initial: true) { _, target in
                    guard let target else { return }
                    DispatchQueue.main.async {
                        guard model.scrollTarget == target else { return }
                        proxy.scrollTo(target, anchor: .center)
                        model.scrollTarget = nil
                    }
                }
            }
        }
    }

    private func visibleCards(_ rows: [OutlineRow], height: CGFloat) -> some View {
        let visible = Int((height / pitch).rounded(.up)) + 1
        let first = min(position.first, max(0, rows.count - visible))
        let top = max(0, first - 3)
        let end = min(rows.count, first + visible + 3)
        let target = model.scrollTarget.flatMap { id in rows.firstIndex { $0.id == id } }
        return VStack(alignment: .leading, spacing: 0) {
            gap(0..<top, target: target, rows: rows)
            ForEach(rows[top..<end]) { row in
                CardRow(row: row).frame(height: pitch)
                    .onAppear {
                        if model.selfTestUsesThreads, model.selectedItem == row.id {
                            model.lastJumpDrawn = row.id
                        }
                    }
            }
            gap(end..<rows.count, target: target, rows: rows)
        }
        .onGeometryChange(for: Int.self, of: { frame in
            Int(max(0, -frame.frame(in: .named(Anchor.viewport)).minY) / pitch)
        }) { first in
            position.first = first
            if model.selfTestUsesThreads { print("selftest: first outline row \(first), height \(height)") }
        }
        .padding(12)
    }

    /// A scroll target outside the current slice needs a real place in the
    /// stack. Split the spacer at the requested row until it comes into view.
    @ViewBuilder private func gap(_ range: Range<Int>, target: Int?, rows: [OutlineRow]) -> some View {
        if let target, range.contains(target) {
            Color.clear.frame(height: CGFloat(target - range.lowerBound) * pitch)
            Color.clear.frame(height: pitch).id(rows[target].id)
            Color.clear.frame(height: CGFloat(range.upperBound - target - 1) * pitch)
        } else {
            Color.clear.frame(height: CGFloat(range.count) * pitch)
        }
    }
}

struct CardRow: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var box = HeightBox()
    let row: OutlineRow

    var body: some View {
        let item = row.item
        let selected = model.selectedItem == item.id
        HStack(spacing: 6) {
            Button { model.toggle(item.id) } label: {
                Image(systemName: model.expanded.contains(item.id) ? "chevron.down" : "chevron.right")
                    .frame(width: 14, height: 14)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color(Theme.muted))
            .opacity(row.hasChildren ? 1 : 0)
            .disabled(!row.hasChildren)

            StatusControl(item: item)
            Text(item.displayID(inLane: !model.isSearching)).font(Theme.mono).foregroundStyle(Color(Theme.muted))
            Text(item.title).fontWeight(item.kind == .segment ? .semibold : .regular).lineLimit(1)
            if let counter = model.counterText(item.id) {
                Text(counter)
                    .font(Theme.body)
                    .monospacedDigit()
                    .foregroundStyle(Color(Theme.muted))
                    .fixedSize()
                    .help(model.counterHelp(item.id) ?? "")
            }
            Spacer(minLength: 8)
            Badges(item: item)
        }
        .modifier(FlatRow(selected: selected))
        .overlay { DropMark(zone: model.dropTarget?.id == item.id ? model.dropTarget?.zone : nil) }
        .opacity(item.status.isOpen ? 1 : 0.5)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedItem = item.id }
        .contextMenu {
            Button("Copy ID") { model.copyID(item.id) }
            if model.isEditable {
                Button("Move to...") { model.prompt = .moveTo(id: item.id) }
                Button("New child") { model.prompt = .newItem(parent: item.id) }
            }
            PriorityMenu(item: item)
            HoldMenu(item: item)
        }
        .onGeometryChange(for: CGFloat.self, of: \.size.height) {
            box.height = $0
            model.rowHeight = $0
        }
        .modifier(CardDrag(item: item, box: box))
        .padding(.leading, CGFloat(row.depth) * 20)
    }
}

/// Where a drop would land: a line above or below the card, or a frame round it for "under this".
struct DropMark: View {
    let zone: DropZone?

    var body: some View {
        switch zone {
        case .before?: VStack { Color(Theme.teal).frame(height: 2); Spacer() }
        case .after?: VStack { Spacer(); Color(Theme.teal).frame(height: 2) }
        case .into?: RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.teal), lineWidth: 2)
        case nil: EmptyView()
        }
    }
}

struct CardDrag: ViewModifier {
    @EnvironmentObject private var model: AppModel
    let item: Item
    let box: HeightBox

    func body(content: Content) -> some View {
        if model.isEditable, !model.isSearching {
            content
                .onDrag {
                    model.dragging = item.id
                    return NSItemProvider(object: item.id as NSString)
                }
                .onDrop(of: [.text], delegate: CardDrop(model: model, target: item.id, box: box))
        } else {
            content
        }
    }
}

/// The text a drag carries, on the main queue.
func readPayload(of provider: NSItemProvider, then use: @escaping (String?) -> Void) {
    _ = provider.loadObject(ofClass: NSString.self) { text, _ in
        let payload = (text as? NSString).map { $0 as String }
        DispatchQueue.main.async { use(payload) }
    }
}

struct CardDrop: DropDelegate {
    let model: AppModel
    let target: String
    let box: HeightBox

    private func plan(_ info: DropInfo) -> (dragged: String, zone: DropZone)? {
        guard let dragged = model.dragging else { return nil }
        let zone = DropZone.at(y: info.location.y, height: box.height)
        return DropPlan.plan(model.store, dragged: dragged, target: target, zone: zone) == nil ? nil : (dragged, zone)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        let found = plan(info)
        model.dropTarget = found.map { (target, $0.zone) }
        return DropProposal(operation: found == nil ? .forbidden : .move)
    }

    func dropExited(info: DropInfo) {
        model.dropTarget = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { model.dropTarget = nil }
        guard let found = plan(info), let provider = info.itemProviders(for: [.text]).first else {
            model.dragging = nil
            return false
        }
        readPayload(of: provider) { [model, target] in model.drop(found.dragged, on: target, zone: found.zone, payload: $0) }
        return true
    }
}

/// The glyph, which is also the control: a click toggles open and done, a right click has the rest.
struct StatusControl: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        if model.isEditable {
            if model.opensMenu(item) {
                Menu { choices } label: { StatusGlyph(status: item.status) }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    // A menu's label takes the tint and not its own colour.
                    .tint(Color(StatusGlyph(status: item.status).tone))
            } else {
                Button { model.toggleStatus(item) } label: { StatusGlyph(status: item.status) }
                    .buttonStyle(.plain)
                    .contextMenu { choices }
            }
        } else {
            StatusGlyph(status: item.status)
        }
    }
}

extension StatusControl {
    @ViewBuilder fileprivate var choices: some View {
        ForEach(ItemStatus.allCases, id: \.self) { status in
            Button(status.requiresNote ? "\(status.rawValue)..." : status.rawValue) { model.choose(status, for: item) }
                .disabled(status == item.status)
        }
    }
}

struct StatusGlyph: View {
    let status: ItemStatus

    var body: some View {
        Image(systemName: symbol).foregroundStyle(Color(tone)).help(status.rawValue)
    }

    var tone: NSColor {
        switch status {
        case .done: return Theme.tealInk
        case .open, .partial: return Theme.ink
        case .declined, .killed, .deferred: return Theme.muted
        }
    }

    private var symbol: String {
        switch status {
        case .open: return "circle"
        case .partial: return "circle.lefthalf.filled"
        case .done: return "checkmark.circle.fill"
        case .declined, .killed: return "xmark.circle"
        case .deferred: return "clock"
        }
    }
}

struct Badges: View {
    @EnvironmentObject private var model: AppModel
    let item: Item
    /// In an outline a project's own IDs drop the letter, as the cards do.
    var inLane = true

    var body: some View {
        HStack(spacing: 4) {
            if !model.store.conflicts(of: item.id).isEmpty {
                Tag(text: "conflict", tone: .blocked).help("Two items claim this plan ID")
            }
            let cause = model.store.waitingCause(of: item)
            if let cause, let badge = cause.badge(on: item.id, name: lane) {
                Tag(text: badge, tone: tone(for: cause.state)).help(cause.reason)
            }
            if model.hasDraft(item.id) {
                Tag(text: "unsaved", tone: .held).help("An open edit, kept until you save or cancel it")
            }
            if let name = item.claimedBy {
                Tag(text: name, tone: .claim).help("Claimed by \(name) since \(item.claimed ?? "an unknown date")")
            }
            // The plan's raw markers, less the one the badge already says.
            ForEach(rawMarkers(besides: cause), id: \.self) { Tag(text: $0, tone: .neutral) }
            if let size = item.size { Tag(text: size, tone: .neutral) }
        }
    }

    private func lane(_ id: String) -> String {
        model.store.item(id)?.displayID(inLane: inLane && !model.isSearching && model.store.item(id)?.project == item.project) ?? id
    }

    private func rawMarkers(besides cause: Readiness?) -> [String] {
        let shown = cause?.source == item.id && cause?.fromMarker == true ? cause?.state : nil
        return item.markers.filter { marker in
            switch marker {
            case "hold": return shown != .held
            case "blocked": return shown != .blocked
            case "owner": return shown != .needsOwner
            default: return true
            }
        }
    }

    private func tone(for state: Readiness.State) -> BadgeTone {
        switch state {
        case .blocked: return .blocked
        case .held: return .held
        default: return .owner
        }
    }
}

struct Tag: View {
    let text: String
    let tone: BadgeTone

    var body: some View {
        Text(text)
            .font(Theme.caption)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .foregroundStyle(Color(tone.text))
            .background(tone.ground, in: Capsule())
    }
}

extension View {
    /// A click on a list's empty space closes the open item and brings the overview back, in every
    /// list. A card's own click takes precedence.
    func backToOverview(_ model: AppModel) -> some View {
        contentShape(Rectangle()).onTapGesture { model.showOverview() }
    }
}
