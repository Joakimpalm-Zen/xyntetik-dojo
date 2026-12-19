import AppKit
import SwiftUI
import XHSCore

// The Runner tab of the Mac window: the card at the top, and the advanced controls below it. Every word and
// fraction is the core's (`RunnerTab`, `RunnerLocalView`); this file only draws them.

/// Whether the advanced controls are open, owned by the view. StateObject also works with the Command Line Tools SDK.
private final class RunnerOpen: ObservableObject {
    @Published var value = false
}

/// What the Runner tab shows: Refresh above the rows the core made. The rows are plain text, drawn as
/// they are: nothing in them is read as markup, whatever the control program said. Nothing here asks by
/// itself: the tab asks when it is opened (`AppModel.show`) and when Refresh is pressed.
struct RunnerRows: View {
    @EnvironmentObject private var model: AppModel
    /// The advanced controls are open: they open by themselves when a press there brings rows back.
    @StateObject private var advanced = RunnerOpen()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Refresh") { model.runnerTab?.look() }
                .help("Look again. It starts nothing")
                .buttonStyle(.quiet)
                .disabled(model.runnerLooking)
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let card = model.runnerLocal { RunnerCard(card: card) }
                    DisclosureGroup(isExpanded: $advanced.value) { advancedRows } label: { Text("Advanced controls").bold() }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .onChange(of: model.runnerGroups.isEmpty) { _, empty in if !empty { advanced.value = true } }
        .onDisappear { model.runnerTab?.stopMonitoring() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMiniaturizeNotification)) { _ in
            model.runnerTab?.stopMonitoring()
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    /// Today's Manage view, as it was: the controller's controls and the look's rows.
    @ViewBuilder private var advancedRows: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.runnerTab?.canManage == true {
                HStack {
                    Button(model.runnerGroups.isEmpty ? "Manage" : "Update controls") { model.runnerTab?.manage() }
                        .help("Connect to the local supervisor, starting it if needed")
                    Button("Start Primary") { model.runnerTab?.startPrimary() }
                        .help("Start the model set up for Primary, through the local supervisor")
                }
                .buttonStyle(.quiet)
                .disabled(model.runnerLooking)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(model.runnerGroups.enumerated()), id: \.offset) { index, group in
                    VStack(alignment: .leading, spacing: 6) {
                        if let fields = group.comparison {
                            HStack(alignment: .firstTextBaseline, spacing: 12) {
                                Text(verbatim: group.title).frame(maxWidth: .infinity, alignment: .leading)
                                Text(verbatim: fields.requested).frame(maxWidth: .infinity, alignment: .leading)
                                Text(verbatim: fields.loaded).frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .fontWeight(fields.heading ? .semibold : .regular)
                            .textSelection(.enabled)
                        } else {
                            Text(verbatim: group.title).textSelection(.enabled)
                        }
                        if let meter = group.meter {
                            Canvas { context, size in
                                let a = size.width * meter.runner
                                let b = size.width * meter.other
                                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.secondary.opacity(0.22)))
                                context.fill(Path(CGRect(x: 0, y: 0, width: a, height: size.height)), with: .color(.teal))
                                context.fill(Path(CGRect(x: a, y: 0, width: b, height: size.height)), with: .color(.secondary))
                            }
                            .frame(height: 8)
                        }
                        ForEach(group.form?.visibleFields ?? [], id: \.key) { field in
                            HStack {
                                Text(verbatim: field.label).frame(width: 260, alignment: .leading)
                                TextField(field.label, text: Binding(
                                    get: { model.runnerValues[field.key] ?? field.value },
                                    set: { model.runnerValues[field.key] = $0 }
                                )).labelsHidden()
                                if field.file {
                                    Button("Browse…") {
                                        let panel = NSOpenPanel()
                                        panel.title = "Choose a local file"
                                        if panel.runModal() == .OK, let url = panel.url {
                                            model.runnerValues[field.key] = url.path
                                        }
                                    }.buttonStyle(.quiet)
                                }
                            }
                            .disabled(field.disabledReason != nil)
                            if let reason = field.disabledReason {
                                Text(verbatim: reason).foregroundStyle(.secondary)
                            }
                        }
                        if !group.actions.isEmpty {
                            HStack {
                                ForEach(Array(group.actions.enumerated()), id: \.offset) { key, action in
                                    Button(action.title) { model.runnerTab?.manage(group: index, action: key, values: model.runnerValues) }
                                        .buttonStyle(.quiet)
                                }
                            }
                        }
                        Divider()
                    }
                    .padding(.vertical, 4)
                }
                ForEach(Array(model.runnerRows.enumerated()), id: \.offset) { _, row in
                    Text(verbatim: row.text)
                        .foregroundStyle(Color(row.warns ? Theme.coralInk : Theme.ink))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }
}

/// The card at the top of the Runner tab: this computer's memory, the model and context lists, Runner's fit and the
/// card's buttons. Every word and fraction is the core's (`RunnerLocalView`); this only draws them, as plain text.
struct RunnerCard: View {
    @EnvironmentObject private var model: AppModel
    let card: RunnerLocalView

    private func ink(_ tone: RunnerLocalView.Line.Tone) -> Color {
        switch tone {
        case .plain: return Color(Theme.ink)
        case .muted: return Color(Theme.muted)
        case .warn: return Color(Theme.coralInk)
        }
    }

    private func line(_ line: RunnerLocalView.Line) -> some View {
        Text(verbatim: line.text)
            .foregroundStyle(ink(line.tone))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Runner on this computer").bold()
            line(card.status)
            ForEach(Array(card.bars.enumerated()), id: \.offset) { _, bar in
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: bar.title).fontWeight(.semibold)
                    RunnerCardBar(bar: bar).frame(height: 12)
                    ForEach(Array(bar.lines.enumerated()), id: \.offset) { _, text in line(text) }
                }
            }
            if let note = card.readingsNote { line(note) }
            if let disk = card.disk { line(disk) }
            Divider().padding(.vertical, 2)
            if !card.models.isEmpty {
                Picker("Model", selection: Binding(get: { card.model ?? "" }, set: { model.runnerTab?.chooseModel($0) })) {
                    ForEach(card.models, id: \.id) { option in Text(verbatim: option.title).tag(option.id) }
                }
                .pickerStyle(.menu)
            }
            if !card.contexts.isEmpty {
                Picker("Context", selection: Binding(get: { card.context }, set: { model.runnerTab?.chooseContext($0) })) {
                    ForEach(card.contexts, id: \.id) { option in Text(verbatim: option.title).tag(option.id) }
                }
                .pickerStyle(.menu)
            }
            if let note = card.modelsNote { line(note) }
            ForEach(Array(card.preview.enumerated()), id: \.offset) { _, text in line(text) }
            if !card.actions.isEmpty {
                HStack {
                    ForEach(card.actions, id: \.id) { action in
                        Button(action.title) { model.runnerTab?.localAction(action.id) }.disabled(!action.enabled)
                    }
                }
                .buttonStyle(.quiet)
            }
            if let note = card.note { line(.init(note, tone: .muted)) }
            ForEach(Array(card.receipt.enumerated()), id: \.offset) { _, text in line(.init(text)) }
        }
    }
}

/// One memory pool: measured use filled (Runner's share teal, the rest grey), Runner's estimate for the choice as an
/// outline from where the use ends (coral when Runner's fit says it does not fit, with a mark where it runs past the
/// end), and a pool without numbers as an empty dashed track.
private struct RunnerCardBar: View {
    let bar: RunnerLocalView.Bar

    var body: some View {
        Canvas { context, size in
            let whole = CGRect(origin: .zero, size: size)
            context.fill(Path(whole), with: .color(.secondary.opacity(0.18)))
            guard bar.drawn else {
                context.stroke(Path(whole.insetBy(dx: 0.5, dy: 0.5)), with: .color(Color(Theme.muted).opacity(0.6)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                return
            }
            let runner = min(1, max(0, bar.runner ?? 0))
            let other = min(1 - runner, max(0, bar.other))
            let a = size.width * runner, b = size.width * other
            context.fill(Path(CGRect(x: 0, y: 0, width: a, height: size.height)), with: .color(Color(Theme.teal)))
            context.fill(Path(CGRect(x: a, y: 0, width: b, height: size.height)), with: .color(.secondary.opacity(0.6)))
            if let estimate = bar.estimate {
                let x = a + b, width = size.width * max(0, estimate)
                let end = min(size.width, x + width)
                let ink = Color(bar.estimateFits ? Theme.tealInk : Theme.coral)
                let outline = CGRect(x: x + 0.75, y: 0.75, width: max(1, end - x - 1.5), height: size.height - 1.5)
                context.stroke(Path(outline), with: .color(ink), style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                if x + width > size.width {
                    context.fill(Path(CGRect(x: size.width - 3, y: 0, width: 3, height: size.height)), with: .color(Color(Theme.coral)))
                }
            }
        }
    }
}
