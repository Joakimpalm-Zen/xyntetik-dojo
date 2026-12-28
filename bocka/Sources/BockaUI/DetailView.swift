import BockaCore
import SwiftUI

/// What the Edit button holds until Save; the lists are comma-separated text.
struct Draft {
    var title: String
    var size: String
    var body: String
    var runsOn: String
    var repos: String
}

final class DraftForm: ObservableObject {
    @Published var draft: Draft?
    /// The item as Edit found it. A reload refreshes the file hashes, so the mutation layer's guard
    /// cannot see an agent's edit that landed while this form was open; this comparison can.
    var base: Item?

    /// A binding to the open draft that survives the draft being cleared. SwiftUI reads the editor's
    /// bindings once more after Save or Cancel sets the draft to nil, before it removes the editor;
    /// the unwrapping binding SwiftUI offers (`Binding($form.draft)`) traps on that read and took
    /// the app down. This one answers with the last draft it saw and ignores writes once closed.
    func binding(startingFrom opened: Draft) -> Binding<Draft> {
        Binding(get: { self.draft ?? opened },
                set: { if self.draft != nil { self.draft = $0 } })
    }
}

struct DetailView: View {
    @EnvironmentObject private var model: AppModel
    @ObservedObject var form: DraftForm
    let item: Item

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let opened = form.draft {
                    editor(form.binding(startingFrom: opened))
                } else {
                    header
                }
                if form.draft == nil {
                    ForEach(DetailSection.allCases, id: \.self) { section($0) }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: form.draft == nil, initial: true) { _, closed in model.editorOpen = !closed }
        .onChange(of: model.editCommand) { _, command in
            guard let command else { return }
            model.editCommand = nil
            run(command)
        }
    }

    @ViewBuilder private func section(_ section: DetailSection) -> some View {
        switch section {
        case .text: text
        case .strip: strip
        case .waiting: if item.kind != .project { WaitingView(item: item) }
        case .conflicts:
            let conflicts = model.store.conflicts(of: item.id)
            if !conflicts.isEmpty { ChipRow(label: "Conflicts with", ids: conflicts) }
        case .dependencies: DependenciesView(item: item)
        case .mentions: if !item.mentions.isEmpty { MentionsView(item: item) }
        case .history: HistoryView(item: item)
        }
    }

    /// What the self-test asks for, through the same functions the buttons call.
    private func run(_ command: EditCommand) {
        switch command {
        case .open: openEditor()
        case .setTitle(let title): form.draft?.title = title
        case .setSize(let size): form.draft?.size = size
        case .setBody(let body): form.draft?.body = body
        case .save: if let draft = form.draft { save(draft) }
        case .cancel: form.draft = nil
        }
    }

    private func openEditor() {
        form.base = item
        form.draft = Draft(title: item.title, size: item.size ?? "", body: item.body,
                           runsOn: item.runsOn.joined(separator: ", "), repos: item.repos.joined(separator: ", "))
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(item.title).font(Theme.title).fontWeight(.semibold).textSelection(.enabled)
            HStack {
                StatusControl(item: item)
                Text(item.id).font(Theme.mono).textSelection(.enabled)
                if let badges = Badges(item: item, model: model, inLane: false) { badges }
                Spacer()
                // An item opened in place from another list goes to its own from here
                if model.selectionIsOutsideItsList {
                    Button("Show in List") { model.showInList() }
                        .buttonStyle(.quiet)
                        .help("Go to \(item.id) in its project's list")
                }
                if model.isEditable, item.kind != .project {
                    Button("Edit", action: openEditor).buttonStyle(.quiet)
                }
            }
        }
    }

    private func editor(_ draft: Binding<Draft>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Title", text: draft.title).font(Theme.title)
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 6) {
                GridRow { Text("Size"); TextField("S, M, L, XL or M-L", text: draft.size) }
                GridRow { Text("Runs on"); TextField("Comma separated", text: draft.runsOn) }
                GridRow { Text("Repos"); TextField("Comma separated", text: draft.repos) }
            }
            TextEditor(text: draft.body)
                .scrollContentBackground(.hidden)
                .background(Color(Theme.surface))
                .font(Theme.mono)
                .frame(minHeight: 300)
                .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.line)))
            HStack {
                Spacer()
                Button("Cancel") { form.draft = nil }.buttonStyle(.quiet)
                Button("Save") { save(draft.wrappedValue) }.keyboardShortcut("s").buttonStyle(.primary)
            }
        }
    }

    private func save(_ draft: Draft) {
        guard model.store.item(item.id) == form.base else {
            model.message = "\(item.id) changed on disk while you were editing. Nothing was written: copy your text, Cancel and edit again."
            return
        }
        func words(_ text: String) -> [String] {
            text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        let size = draft.size.trimmingCharacters(in: .whitespaces)
        let edit = ItemEdit(title: draft.title, size: .some(size.isEmpty ? nil : size), body: draft.body,
                            runsOn: words(draft.runsOn), repos: words(draft.repos))
        // A refusal keeps the editor open, with the reason on the status line.
        if model.perform({ try $0.edit(item.id, edit) }) != nil { form.draft = nil }
    }

    /// The facts about the item, small and on one line where they fit. Empty fields wait in the Add menu.
    private var strip: some View {
        let strip = model.store.detailStrip(of: item)
        return VStack(alignment: .leading, spacing: 6) {
            FlowLayout(spacing: 12) {
                ForEach(strip.facts) { fact in
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(fact.name).foregroundStyle(Color(Theme.muted))
                        Text(fact.value).textSelection(.enabled)
                    }
                    .font(Theme.caption)
                }
                Toggle(isOn: Binding(get: { item.reviewed }, set: { value in model.perform { try $0.setReviewed(item.id, value) } })) {
                    Text("Reviewed").font(Theme.caption).foregroundStyle(Color(Theme.muted))
                }
                .controlSize(.small)
                .disabled(!model.isEditable || item.kind == .project)
                // In or out of the owner's priority queue, and its place, moved one step at a time
                let spot = model.queuePlace(item.id)
                Toggle(isOn: Binding(get: { item.priority != nil }, set: { value in model.setQueued(item.id, value) })) {
                    Text(spot.map { "Priority \($0.place) of \($0.of)" } ?? "Priority").font(Theme.caption).foregroundStyle(Color(Theme.muted))
                }
                .controlSize(.small)
                .disabled(!model.isEditable || item.kind == .project || !item.status.isOpen)
                if let spot, model.isEditable {
                    HStack(spacing: 6) {
                        Button("Up") { model.moveInQueue(item.id, up: true) }.buttonStyle(.quiet).disabled(spot.place == 1)
                        Button("Down") { model.moveInQueue(item.id, up: false) }.buttonStyle(.quiet).disabled(spot.place == spot.of)
                    }
                    .font(Theme.caption)
                }
                addMenu
            }
            if item.status.requiresNote || item.statusNote != nil {
                HStack(alignment: .firstTextBaseline) {
                    Text("Status note").foregroundStyle(Color(Theme.muted))
                    Text(item.statusNote ?? "None").textSelection(.enabled)
                    if model.isEditable, item.status.requiresNote {
                        Button("Edit") { model.prompt = .statusNote(id: item.id, status: item.status) }.buttonStyle(.quiet)
                    }
                }
                .font(Theme.caption)
            }
            ForEach(strip.lines, id: \.self) { Text($0).font(Theme.caption).textSelection(.enabled) }
        }
    }

    @ViewBuilder private var addMenu: some View {
        let hidden = model.store.hiddenFields(of: item, wanted: model.wantedFields)
        if model.isEditable, item.kind != .project, !hidden.isEmpty {
            Menu {
                ForEach(hidden, id: \.self) { field in
                    Button(field.label) { model.wantedFields.insert(field) }
                }
            } label: {
                Text("Add").font(Theme.caption)
            }
            .menuStyle(.borderlessButton)
            .tint(Color(Theme.ink))
            .fixedSize()
            .help("Add a hold, an owner field or a link")
        }
    }

    @ViewBuilder private var text: some View {
        if let holder = item.definedIn, let host = model.store.item(holder) {
            ChipRow(label: "Text is in", ids: [holder])
            BodyBlocks(blocks: BodyDisplay.blocks(of: host))
        } else if let holder = item.definedIn, let note = model.store.notes.first(where: { $0.name == holder }) {
            Text("Text is in the note \(note.title)").foregroundStyle(Color(Theme.muted))
            BodyBlocks(blocks: BodyDisplay.blocks(in: note.body))
        } else {
            BodyBlocks(blocks: BodyDisplay.blocks(of: item))
        }
    }
}

/// The hold and what the owner must settle, each set here with a line of text.
struct WaitingView: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        let shown = model.store.shownFields(of: item, wanted: model.wantedFields).filter(\.isWaiting)
        if !shown.isEmpty || item.claimedBy != nil || canClaim || !item.markers.isEmpty || item.ownerProblem != nil {
            VStack(alignment: .leading, spacing: 8) {
                if !shown.isEmpty || !item.markers.isEmpty || item.ownerProblem != nil { Text("Hold and owner").font(Theme.heading) }
                claimRow
                if shown.contains(.hold) {
                    WaitingRow(label: "Hold", value: item.hold, hint: "Reason, then Return", clear: "Release", item: item) { try $0.setHold($1, $2) }
                }
                if item.ownerDecision != nil {
                    WaitingRow(label: "Owner decision", value: item.ownerDecision, hint: "", clear: "Clear", item: item) { try $0.setOwnerDecision($1, $2) }
                    AnswerButtons(item: item)
                } else if shown.contains(.ownerDecision), model.isEditable {
                    DecisionForm(item: item)
                }
                if shown.contains(.ownerAction) {
                    WaitingRow(label: "Owner action", value: item.ownerAction, hint: "What to do, then Return", clear: "Clear", item: item) { try $0.setOwnerAction($1, $2) }
                    ActionButtons(item: item)
                }
                if let said = item.problem {
                    Text("You reported a problem on \(said.date): \(said.comment). It is back with the agents.")
                        .font(Theme.caption).foregroundStyle(Color(Theme.ink)).textSelection(.enabled)
                }
                if !item.markers.isEmpty { markers }
            }
        }
    }

    private var canClaim: Bool { model.isEditable && model.store.readiness(of: item).isReady }

    @ViewBuilder private var claimRow: some View {
        if let name = item.claimedBy {
            HStack(alignment: .firstTextBaseline) {
                Text("Claimed by \(name) since \(item.claimed ?? "an unknown date")").textSelection(.enabled)
                Spacer()
                if model.isEditable { Button("Release") { model.release(item.id) }.buttonStyle(.quiet) }
            }
        } else if canClaim {
            Button("Claim") { model.claim(item.id) }.buttonStyle(.quiet)
        }
    }

    /// The plan's markers count until they are cleared, so this is where that is done.
    private var markers: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Marked in the plan").foregroundStyle(Color(Theme.muted))
            FlowLayout(spacing: 4) {
                ForEach(item.markers, id: \.self) { marker in
                    HStack(spacing: 2) {
                        Tag(text: marker, tone: .neutral)
                        if model.isEditable {
                            Button { model.clearMarker(marker, on: item) } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(Theme.muted))
                            .help("Clear this marker")
                        }
                    }
                }
            }
        }
    }
}

final class DecisionFields: ObservableObject {
    @Published var question = ""
    @Published var labels = Array(repeating: "", count: OwnerOptions.allowed.upperBound)
    @Published var whys = Array(repeating: "", count: OwnerOptions.allowed.upperBound)
}

/// A new question and its picklist, saved together: the question alone cannot be filed.
struct DecisionForm: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var fields = DecisionFields()
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Owner decision").foregroundStyle(Color(Theme.muted))
            TextField("The question", text: $fields.question).controlSize(.small)
            ForEach(fields.labels.indices, id: \.self) { index in
                HStack(spacing: 6) {
                    TextField(index == 0 ? "The recommended answer" : "Another answer", text: $fields.labels[index])
                    TextField("Why, in a few words", text: $fields.whys[index])
                }
                .controlSize(.small)
            }
            HStack {
                Text("Two to four answers, the recommended one first.").font(Theme.caption).foregroundStyle(Color(Theme.muted))
                Spacer()
                Button("Save question") {
                    model.saveDecision(item.id, question: fields.question, labels: fields.labels, whys: fields.whys)
                }
                .buttonStyle(.primary)
            }
        }
    }
}

struct WaitingRow: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var form = TextForm()
    let label: String
    let value: String?
    let hint: String
    let clear: String
    let item: Item
    let set: (inout Mutator, String, String?) throws -> ChangeSet

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).foregroundStyle(Color(Theme.muted))
            if let value {
                HStack(alignment: .firstTextBaseline) {
                    Text(value).textSelection(.enabled)
                    Spacer()
                    if model.isEditable {
                        Button(clear) { model.perform { try set(&$0, item.id, nil) } }.buttonStyle(.quiet)
                    }
                }
            } else if model.isEditable {
                TextField(hint, text: $form.text)
                    .controlSize(.small)
                    .onSubmit {
                        if model.perform({ try set(&$0, item.id, form.text) }) != nil { form.text = "" }
                    }
            }
        }
    }
}

/// The latest lines of the change log for this item.
struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        let entries = model.history(of: item.id)
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("History").font(Theme.heading)
                ForEach(Array(entries.enumerated()), id: \.offset) { _, entry in
                    VStack(alignment: .leading, spacing: 1) {
                        Text(ChangeLog.headline(entry)).font(Theme.caption).foregroundStyle(Color(Theme.muted))
                        ForEach(ChangeLog.lines(entry, id: item.id), id: \.self) { Text($0).font(Theme.caption).lineLimit(2) }
                        // The picture this entry attached, at the entry
                        if let line = Pictures.attached(by: entry, id: item.id) {
                            PictureView(line: line, size: .thumbnail).padding(.top, 2)
                        }
                    }
                }
            }
        }
    }
}

struct DependenciesView: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        let shown = model.store.shownFields(of: item, wanted: model.wantedFields)
        let blocks = model.store.blocks(item.id)
        if !blocks.isEmpty || shown.contains(where: { !$0.isWaiting }) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Dependencies").font(Theme.heading)
                if shown.contains(.blockedBy) { LinkRow(label: "Blocked by", type: .blockedBy, item: item) }
                if !blocks.isEmpty { ChipRow(label: "Blocks", ids: blocks) }
                if shown.contains(.sameAs) { LinkRow(label: "Same as", type: .sameAs, item: item) }
                if shown.contains(.related) { LinkRow(label: "Related", type: .related, item: item) }
            }
        }
    }
}

struct LinkRow: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var form = TextForm()
    let label: String
    let type: LinkType
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).foregroundStyle(Color(Theme.muted))
            if item[keyPath: type.keyPath].isEmpty, !model.isEditable { Text("None").foregroundStyle(Color(Theme.muted)) }
            FlowLayout(spacing: 4) {
                ForEach(item[keyPath: type.keyPath], id: \.self) { target in
                    HStack(spacing: 2) {
                        Chip(id: target)
                        if model.isEditable {
                            Button { model.perform { try $0.unlink(item.id, type, target) } } label: {
                                Image(systemName: "xmark.circle.fill")
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(Theme.muted))
                            .help("Remove")
                        }
                    }
                }
                if model.isEditable, item.kind != .project {
                    TextField("Add ID", text: $form.text)
                        .controlSize(.small)
                        .frame(width: 90)
                        .onSubmit {
                            let target = form.text.trimmingCharacters(in: .whitespaces)
                            if !target.isEmpty, model.perform({ try $0.link(item.id, type, target) }) != nil { form.text = "" }
                        }
                }
            }
        }
    }
}

/// A mention as a split button in the flat quiet look: the ID goes there, the arrow opens the links.
/// Under the pointer its hairline darkens, as a quiet button's does.
struct MentionChip: View {
    let target: String
    let hint: String
    let jump: () -> Void
    let make: (LinkType) -> Void
    @StateObject private var pointer = HoverBox()

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: FlatLook.corner)
        HStack(spacing: 0) {
            Button(target, action: jump)
                .buttonStyle(.plain)
                .padding(.leading, FlatLook.paddingH).padding(.trailing, 6)
                .help(hint)
            Rectangle().fill(Color(Theme.line)).frame(width: 1, height: 12)
            Menu {
                Button("Make this: blocked by") { make(.blockedBy) }
                Button("Make this: same as") { make(.sameAs) }
                Button("Make this: related") { make(.related) }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .controlSize(.mini)
            .fixedSize()
            .padding(.horizontal, 4)
            .accessibilityLabel("Link \(target)")
            .help("Make \(target) a link of this item")
        }
        .font(FlatLook.font)
        .foregroundStyle(Color(Theme.ink))
        .tint(Color(Theme.ink))
        .padding(.vertical, FlatLook.paddingV)
        .background(Color(Theme.paper), in: shape)
        .overlay(shape.strokeBorder(Color(pointer.isOver ? Theme.rule : Theme.line), lineWidth: 1))
        .fixedSize()
        .onHover { pointer.isOver = $0 }
    }
}

struct MentionsView: View {
    @EnvironmentObject private var model: AppModel
    let item: Item

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Mentions").foregroundStyle(Color(Theme.muted))
            FlowLayout(spacing: 4) {
                ForEach(item.mentions, id: \.self) { target in
                    if model.isEditable, canLink(target) {
                        MentionChip(target: target, hint: hint(target), jump: { model.jump(to: target) }, make: { make($0, target) })
                    } else {
                        Chip(id: target)
                    }
                }
            }
        }
    }

    private func canLink(_ target: String) -> Bool {
        model.store.item(target) != nil || model.store.retired.contains(target)
    }

    private func hint(_ target: String) -> String {
        model.store.item(target)?.title ?? "Retired: named in the archive"
    }

    private func make(_ type: LinkType, _ target: String) {
        model.perform { try $0.link(item.id, type, target) }
    }
}

struct ChipRow: View {
    let label: String
    let ids: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).foregroundStyle(Color(Theme.muted))
            if ids.isEmpty {
                Text("None").foregroundStyle(Color(Theme.muted))
            } else {
                FlowLayout(spacing: 4) {
                    ForEach(ids, id: \.self) { Chip(id: $0) }
                }
            }
        }
    }
}

/// An ID that jumps to its item, and looks disabled when the item is not in this store.
struct Chip: View {
    @EnvironmentObject private var model: AppModel
    let id: String

    var body: some View {
        let target = model.store.item(id)
        Button(id) { model.jump(to: id) }
            .buttonStyle(.quiet)
            .disabled(target == nil)
            .help(target?.title ?? (model.store.retired.contains(id) ? "Retired: named in the archive" : "Not in this store"))
    }
}

/// A note's editor while it is open, and the note as it opened (the stale check's base). An
/// ObservableObject, as everywhere in this app: @State's macro plugin ships only with Xcode.
final class NoteForm: ObservableObject {
    struct Draft: Equatable {
        var title: String
        var body: String
        let base: Note
    }
    @Published var draft: Draft?

    /// The same guard as DraftForm.binding: SwiftUI reads the editor's bindings once more after Save
    /// or Cancel clears the draft, and the unwrapping binding traps on that read.
    func binding(startingFrom opened: Draft) -> Binding<Draft> {
        Binding(get: { self.draft ?? opened },
                set: { if self.draft != nil { self.draft = $0 } })
    }
}

struct NoteView: View {
    @EnvironmentObject private var model: AppModel
    let note: Note
    @StateObject private var form = NoteForm()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if let opened = form.draft {
                    editor(form.binding(startingFrom: opened))
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        Text(note.title).font(Theme.title).fontWeight(.semibold).textSelection(.enabled)
                        Spacer()
                        if model.isEditable {
                            Button("Retire") { model.retireNote(note.name) }
                                .buttonStyle(.quiet)
                                .help("Take this note out of every view into notes/retired/ (Undo brings it back)")
                            Button("Edit") { form.draft = NoteForm.Draft(title: note.title, body: note.body, base: note) }.buttonStyle(.quiet)
                        }
                    }
                    if let lines = note.sourceLines { Text("Source lines \(lines.description)").foregroundStyle(Color(Theme.muted)) }
                    BodyBlocks(blocks: BodyDisplay.blocks(in: BodyDisplay.withoutLead(note.body, imported: note.sourceLines != nil)))
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // another note, another editor: a draft never follows the sidebar to a different note
        .onChange(of: note.name) { _, _ in form.draft = nil }
        // while the editor is open, the app's single-key shortcuts leave the keys to it
        .onChange(of: form.draft == nil, initial: true) { _, closed in model.editorOpen = !closed }
    }

    private func editor(_ draft: Binding<NoteForm.Draft>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Title", text: draft.title).font(Theme.title)
            TextEditor(text: draft.body)
                .scrollContentBackground(.hidden)
                .background(Color(Theme.surface))
                .font(Theme.mono)
                .frame(minHeight: 300)
                .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Color(Theme.line)))
            HStack {
                Spacer()
                Button("Cancel") { form.draft = nil }.buttonStyle(.quiet)
                Button("Save") {
                    let d = draft.wrappedValue
                    // a refusal keeps the editor open, with the reason on the status line
                    if model.saveNote(note.name, title: d.title, body: d.body, base: d.base) { form.draft = nil }
                }
                .keyboardShortcut("s")
                .buttonStyle(.primary)
            }
        }
    }
}

/// The reflowed text with inline Markdown, wrapping at the pane width.
struct BodyBlocks: View {
    let blocks: [BodyBlock]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let marker = block.marker { Text(marker).foregroundStyle(Color(Theme.muted)) }
                    content(block).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.leading, CGFloat(block.indent) * 16)
            }
        }
    }

    @ViewBuilder private func content(_ block: BodyBlock) -> some View {
        switch block.style {
        case .paragraph: Text(attributed(block.text))
        case .heading: Text(attributed(block.text)).font(Theme.heading)
        case .table: Text(block.text).font(Theme.monoCaption)
        case .picture:
            if let line = block.picture { PictureView(line: line) } else { Text(block.text) }
        }
    }

    private func attributed(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

/// Lays subviews out in rows, wrapping at the proposed width.
struct FlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let frames = place(subviews, width: proposal.width ?? .infinity)
        let bottom = frames.map(\.maxY).max() ?? 0
        let right = frames.map(\.maxX).max() ?? 0
        return CGSize(width: proposal.width ?? right, height: bottom)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, place(subviews, width: bounds.width)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY), proposal: ProposedViewSize(frame.size))
        }
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            // A line longer than the pane wraps in it, and does not run off the edge.
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return frames
    }
}
