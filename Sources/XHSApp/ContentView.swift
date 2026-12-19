import AppKit
import BockaUI
import SwiftUI
import UniformTypeIdentifiers
import XHSCore

// No @State here: in this SDK @State is a macro whose plugin ships only with Xcode.
// View state lives in ObservableObjects, which build with the Command Line Tools.

struct ContentView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            if !model.problem.isEmpty {
                Text(model.problem)
                    .font(.callout)
                    .foregroundStyle(Color(Theme.ink))
                    .frame(maxWidth: .infinity)
                    .padding(6)
                    .background(Color(Theme.coral))
            }
            if !model.lastPanes.isEmpty {
                HStack(spacing: 8) {
                    Text("Saved panes waiting to reopen: \(model.lastPanes.count)").font(.callout)
                    Spacer()
                    Button("Reopen") { model.reopenLast() }.buttonStyle(.primary)
                    Button("Dismiss") { model.dismissLastPanes() }.buttonStyle(.quiet)
                }
                .padding(8)
            }
            // Agents fill the grid. An SSH Runner pane occupies the strip below.
            let agents = model.agents
            // With a plan or the Runner tab there are always two tabs to choose between; without, none until a pane opens.
            if !agents.isEmpty || model.plan != nil || model.runnerTab != nil { TabStrip(agents: agents) }
            UsageStrip(agents: agents)
            if model.shown == .bocka, let plan = model.plan {
                // The plan's own view, from Bocka's package: its bar, its lists and the open item. While
                // another tab is shown it is not in the window, and nothing in the window is the plan's.
                BockaHost.PlanView(model: plan)
            } else if model.shown == .runner {
                RunnerRows()
            } else if agents.isEmpty {
                VStack(spacing: 14) {
                    EnsoMark().frame(width: 96, height: 96)
                    Wordmark(size: 26)
                    Text("Dojo")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Color(Theme.muted))
                    Text("Press + to add Claude, Codex, pi or Antigravity, here or on another machine.")
                        .font(.callout)
                        .foregroundStyle(Color(Theme.muted))
                        .padding(.top, 10)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let selected = agents.first(where: { model.shown == .pane($0.id) }) {
                // The overview tab is the grid; every pane has a tab of its own that fills the window.
                PaneCell(item: selected).id(selected.id).padding(Theme.paneGap)
            } else {
                PaneGrid(items: agents)
            }
            // One strip per Runner pane: this Mac's, and one per host that runs one (D12). Each has its own
            // identity, so a replacement Runner gets a fresh strip (and its log open).
            ForEach(model.items.filter { $0.kind == .runner }, id: \.id) { runner in
                RunnerStrip(item: runner).id(runner.id)
            }
            if let status = model.runnerStatusLine {
                RunnerStatusBar(line: status, busy: model.runnerStatusBusy)
            }
        }
        .background(Paper())
        .frame(minWidth: 640, minHeight: 400)
        .toolbar {
            if #available(macOS 26.0, *) {
                titleItem.sharedBackgroundVisibility(.hidden)
                // Without it the toolbar sets the plus right after the centred title.
                ToolbarSpacer(.flexible)
            } else {
                titleItem
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.picking = true } label: { Image(systemName: "plus") }
                    .foregroundStyle(Color(Theme.tealInk))
                    .help("Add a terminal")
                    .keyboardShortcut("t", modifiers: .command)
            }
        }
        // AppKit pulls a window onto a screen to show a sheet, so a smoke draws the picker in the window.
        .sheet(isPresented: model.smoke ? .constant(false) : $model.picking) {
            PickerSheet().environmentObject(model)
        }
        .overlay {
            if model.smoke, model.picking { PickerSheet().environmentObject(model).background(Color(Theme.surface)) }
        }
    }

    private var titleItem: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            HStack(spacing: 8) {
                EnsoMark().frame(width: 20, height: 20).accessibilityHidden(true)
                Text("Xyntetik Dojo")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color(Theme.brand))
            }
            .fixedSize()
        }
    }
}

/// The SSH Runner along the bottom of the window: one line with its state, a chevron that opens
/// its log above the line (open while it starts, closed once it serves) and a close button that stops it.
struct RunnerStrip: View {
    @EnvironmentObject private var model: AppModel
    let item: AppModel.Item

    var body: some View {
        let info = model.bus.info(item.name)
        VStack(spacing: 0) {
            // The rule parts the strip from the panes; with the log open it sits above the log, and a
            // hairline parts the log from the line below.
            Rectangle().fill(Color(Theme.rule)).frame(height: Theme.ruleWidth)
            if model.runnerLogOpen {
                TerminalHost(view: item.view).frame(height: 240)
                Rectangle().fill(Color(Theme.line)).frame(height: 1)
            }
            HStack(spacing: 8) {
                EnsoMark().frame(width: 14, height: 14)
                Text("Runner").bold().foregroundStyle(Color(Theme.ink))
                // The phase in capitals and colour, a spinner while it loads: serving must read at a glance.
                let phase = RunnerStrip.phase(info?.state)
                if info?.state == .starting { ProgressView().controlSize(.small) }
                Text(phase.word).font(.system(.caption, design: .rounded)).bold().tracking(1)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color(phase.color).opacity(0.18), in: Capsule())
                    .foregroundStyle(Color(phase.color))
                Text(RunnerStrip.status(info)).foregroundStyle(Color(info?.state == .exited ? Theme.coralInk : Theme.muted))
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: model.runnerLogOpen ? "chevron.down" : "chevron.up")
                    .foregroundStyle(Color(Theme.muted))
                    .help(model.runnerLogOpen ? "Hide Runner's log" : "Show Runner's log")
                if model.canReopen(item) {
                    Button("Reopen") { model.reopen(item) }.buttonStyle(.quiet).help("Connect again and resume this session")
                }
                Button { model.close(item.name) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color(Theme.muted))
                    .help("Stop Runner")
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Paper(tone: Theme.surface, density: 0.6))
            .contentShape(Rectangle())
            .onTapGesture { model.runnerLogOpen.toggle() }
        }
        .onAppear { model.runnerLogOpen = info?.state != .running }
        .onChange(of: info?.state) { _, state in if state == .running { model.runnerLogOpen = false } }
    }

    /// The phase word and its colour: coral-ink while loading and when stopped, teal once serving.
    static func phase(_ state: PaneState?) -> (word: String, color: NSColor) {
        switch state {
        case .running: return ("SERVING", Theme.tealInk)
        case .exited: return ("STOPPED", Theme.coralInk)
        default: return ("LOADING", Theme.coralInk)
        }
    }

    /// One phrase after the phase: what is being picked or fetched, what is served, or where to look.
    static func status(_ info: Bus.Info?) -> String {
        guard let info else { return "" }
        switch info.state {
        case .running:
            let place = info.host.isEmpty ? "127.0.0.1:8080" : info.host
            return info.model.isEmpty ? "on \(place)" : "\(info.model) on \(place)"
        case .exited: return "open the log to see why"
        default: return info.model.isEmpty ? "picking a model that fits \(info.host.isEmpty ? "this Mac" : info.host)"
                                           : info.model.replacingOccurrences(of: "fetching ", with: "fetching and loading ")
        }
    }
}

/// One bottom row for the local Runner of the focused pane, or the Primary role fallback.
struct RunnerStatusBar: View {
    @EnvironmentObject private var model: AppModel
    let line: RunnerStatusLine
    let busy: Bool

    fileprivate static func toneColor(_ tone: RunnerStatusLine.Tone) -> NSColor {
        switch tone {
        case .ready: return Theme.tealInk
        case .active: return Theme.blue
        case .warning: return Theme.coralInk
        case .muted: return Theme.muted
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(Color(Theme.rule)).frame(height: Theme.ruleWidth)
            HStack(spacing: 10) {
                HStack(spacing: 0) {
                    RunnerStatusRowLayout(
                        hasSparkline: line.decode.hasSparkline,
                        trailingReserved: line.action != nil ? 96 : 16
                    ) {
                        Text(verbatim: line.scope)
                            .fontWeight(.semibold)
                            .foregroundStyle(Color(Theme.ink))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(line.scope)
                            .accessibilityLabel(line.scope)

                        Text(verbatim: line.condition)
                            .font(.system(.caption, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color(Self.toneColor(line.tone)).opacity(0.14), in: Capsule())
                            .foregroundStyle(Color(Self.toneColor(line.tone)))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(line.conditionDetail)
                            .accessibilityLabel(line.conditionDetail)

                        HStack(spacing: 5) {
                            if !line.memory.label.isEmpty {
                                Text(verbatim: line.memory.label)
                                    .foregroundStyle(Color(Theme.muted))
                            }
                            if let meter = line.memory.meter {
                                RunnerStatusMeterView(meter: meter)
                                    .frame(width: 44, height: 8)
                            }
                            Text(verbatim: line.memory.figure)
                                .foregroundStyle(Color(line.memory.stale ? Theme.muted : Theme.ink))
                        }
                        .opacity(line.memory.stale ? 0.65 : 1)
                        .fixedSize()
                        .help(line.memory.detail)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(line.memory.detail)

                        RunnerDecodeSparklineView(samples: line.decode.samples)
                            .frame(width: 56, height: 14)
                            .opacity(line.decode.stale ? 0.65 : 1)
                            .help(line.decode.detail)
                            .accessibilityLabel(line.decode.detail)

                        Text(verbatim: line.decode.rate)
                            .foregroundStyle(Color(line.decode.stale || line.decode.rate == "Not available" ? Theme.muted : Theme.ink))
                            .opacity(line.decode.stale ? 0.65 : 1)
                            .fixedSize()
                            .help(line.decode.detail)
                            .accessibilityLabel(line.decode.detail)

                        Text(verbatim: line.reuse.text)
                            .foregroundStyle(Color(line.reuse.stale || line.reuse.text == "Not available" ? Theme.muted : Theme.ink))
                            .opacity(line.reuse.stale ? 0.65 : 1)
                            .fixedSize()
                            .help(line.reuse.detail)
                            .accessibilityLabel(line.reuse.detail)

                        Text(verbatim: line.slots.text)
                            .foregroundStyle(Color(line.slots.stale || line.slots.text == "Not available" ? Theme.muted : Theme.ink))
                            .opacity(line.slots.stale ? 0.65 : 1)
                            .fixedSize()
                            .help(line.slots.detail)
                            .accessibilityLabel(line.slots.detail)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
                .onTapGesture { model.openRunnerFromStatusLine() }
                .help(line.summary)

                if let action = line.action {
                    Button(action.title) { model.triggerRunnerStatusAction() }
                        .buttonStyle(.quiet)
                        .disabled(busy)
                        .fixedSize()
                        .layoutPriority(1)
                        .help(action.detail)
                        .accessibilityLabel(action.detail)
                }
            }
            .font(.caption)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Paper(tone: Theme.surface, density: 0.6))
        }
    }
}

private struct RunnerStatusMeterView: View {
    let meter: RunnerMeter

    var body: some View {
        Canvas { context, size in
            let runner = min(1, max(0, meter.runner))
            let other = min(1 - runner, max(0, meter.other))
            let rect = CGRect(origin: .zero, size: size)
            context.fill(Path(roundedRect: rect, cornerRadius: 2), with: .color(Color(Theme.line).opacity(0.65)))
            let a = size.width * CGFloat(runner)
            let b = size.width * CGFloat(other)
            if a > 0 {
                context.fill(Path(CGRect(x: 0, y: 0, width: a, height: size.height)), with: .color(Color(Theme.teal)))
            }
            if b > 0 {
                context.fill(Path(CGRect(x: a, y: 0, width: b, height: size.height)), with: .color(Color(Theme.muted).opacity(0.65)))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct RunnerDecodeSparklineView: View {
    let samples: [RunnerStatusLine.Sample]

    var body: some View {
        Canvas { context, size in
            let count = samples.count
            guard count > 0, size.width > 2, size.height > 2 else { return }
            let padY: CGFloat = 2
            let plotHeight = max(1, size.height - padY * 2)
            func xPos(_ index: Int) -> CGFloat {
                count == 1 ? size.width / 2 : 1 + (CGFloat(index) / CGFloat(count - 1)) * (size.width - 2)
            }
            for index in 0..<count where samples[index].newLoad {
                let splitX = (xPos(max(0, index - 1)) + xPos(index)) / 2
                var rule = Path()
                rule.move(to: CGPoint(x: splitX, y: 0))
                rule.addLine(to: CGPoint(x: splitX, y: size.height))
                context.stroke(rule, with: .color(Color(Theme.rule)), lineWidth: 1)
            }
            var run: [CGPoint] = []
            func flush() {
                guard !run.isEmpty else { return }
                if run.count == 1 {
                    let pt = run[0]
                    let dot = CGRect(x: pt.x - 1.6, y: pt.y - 1.6, width: 3.2, height: 3.2)
                    context.fill(Path(ellipseIn: dot), with: .color(Color(Theme.tealInk)))
                } else {
                    var stroke = Path()
                    stroke.move(to: run[0])
                    for pt in run.dropFirst() { stroke.addLine(to: pt) }
                    context.stroke(stroke, with: .color(Color(Theme.tealInk)),
                                   style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
                }
                run.removeAll(keepingCapacity: true)
            }
            for (index, sample) in samples.enumerated() {
                if sample.newLoad { flush() }
                guard let norm = sample.normalized else {
                    flush()
                    continue
                }
                let clamped = min(1, max(0, norm))
                let y = padY + CGFloat(1 - clamped) * plotHeight
                run.append(CGPoint(x: xPos(index), y: y))
            }
            flush()
        }
        .allowsHitTesting(false)
    }
}

/// Progressive right-to-left collapse for the status row:
/// drops 6 (slots), 5 (reuse), 3 (memory), then the sparkline, while keeping 1 (scope) and 2 (condition).
private struct RunnerStatusRowLayout: Layout {
    var spacing: CGFloat = 12
    var hasSparkline: Bool
    var trailingReserved: CGFloat

    private func compute(_ subviews: Subviews, in availableWidth: CGFloat?) -> [CGSize?] {
        guard subviews.count == 7 else { return subviews.map { $0.sizeThatFits(.unspecified) } }
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let baseStep = availableWidth.map { RunnerStatusLine.step(forWidth: Double($0 + trailingReserved)) } ?? 0

        for step in baseStep...5 {
            let flags = RunnerStatusLine.steppedLayout(step: step, hasSparkline: hasSparkline)
            let enabled: [Bool] = [
                true,
                true,
                flags.showsMemory,
                flags.showsSparkline,
                flags.showsDecodeText,
                flags.showsReuse,
                flags.showsSlots,
            ]
            var optionalWidth: CGFloat = 0
            for idx in 2..<7 where enabled[idx] {
                optionalWidth += spacing + ideals[idx].width
            }
            let totalIdeal = ideals[0].width + spacing + ideals[1].width + optionalWidth
            if let limit = availableWidth {
                if totalIdeal <= limit + 0.5 || step == 5 {
                    var result: [CGSize?] = Array(repeating: nil, count: 7)
                    for idx in 2..<7 where enabled[idx] { result[idx] = ideals[idx] }
                    if totalIdeal <= limit + 0.5 {
                        result[0] = ideals[0]
                        result[1] = ideals[1]
                    } else {
                        let room = max(0, limit - optionalWidth - spacing)
                        let w0 = min(ideals[0].width, max(60, room * 0.55))
                        let s0 = subviews[0].sizeThatFits(ProposedViewSize(width: w0, height: nil))
                        let w1 = max(40, room - s0.width)
                        let s1 = subviews[1].sizeThatFits(ProposedViewSize(width: w1, height: nil))
                        result[0] = s0
                        result[1] = s1
                    }
                    return result
                }
            } else {
                return (0..<7).map { enabled[$0] ? ideals[$0] : nil }
            }
        }
        return ideals.map { Optional($0) }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let shown = compute(subviews, in: proposal.width).compactMap { $0 }
        let width = shown.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, shown.count - 1))
        return CGSize(width: width, height: shown.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, size) in zip(subviews, compute(subviews, in: bounds.width)) {
            guard let size else {
                subview.place(at: CGPoint(x: -100_000, y: bounds.midY), anchor: .leading, proposal: .unspecified)
                continue
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
        }
    }
}

/// A single value owned by a view. StateObject also works with the Command Line Tools SDK.
private final class ViewValue<Value>: ObservableObject {
    @Published var value: Value
    init(_ initial: Value) { value = initial }
}

/// What the Runner tab shows: Refresh above the rows the core made. The rows are plain text, drawn as
/// they are: nothing in them is read as markup, whatever the control program said. Nothing here asks by
/// itself: the tab asks when it is opened (`AppModel.show`) and when Refresh is pressed.
struct RunnerRows: View {
    @EnvironmentObject private var model: AppModel
    /// The advanced controls are open: they open by themselves when a press there brings rows back.
    @StateObject private var advanced = ViewValue(false)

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

/// The tabs above the panes: the plan's when there is one, the Runner's where a control program is beside the
/// app, All (the grid, with the pane count) and one per pane with its state dot and name.
struct TabStrip: View {
    @EnvironmentObject private var model: AppModel
    let agents: [AppModel.Item]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                // The plan's tab, first in the strip.
                if model.plan != nil {
                    TabButton(selected: model.shown == .bocka, action: { model.show(.bocka) }) {
                        BockaHost.Mark().frame(width: 12, height: 12)
                        Text("Bocka").bold()
                    }
                    .help("The plan (Cmd-B)")
                    if model.shown == .bocka {
                        Button("Start Deshi") { model.startWorker() }
                            .help("Choose a checkout for the selected item")
                    }
                }
                // The Runner tab, between the plan's and All, where a control program is beside the app.
                if model.runnerTab != nil {
                    TabButton(selected: model.shown == .runner, action: { model.show(.runner) }) {
                        RunnerMark().frame(width: 12, height: 12)
                        Text("Runner").bold()
                        if let badge = model.runnerBadge {
                            let ink = Color(RunnerStatusBar.toneColor(badge.tone))
                            Text(verbatim: badge.label).font(.caption).bold()
                                .foregroundStyle(ink).padding(.horizontal, 6)
                                .background(ink.opacity(0.14), in: Capsule())
                        }
                    }
                    .help(model.runnerBadge?.detail ?? "Local Runner status and controls")
                }
                TabButton(selected: model.shown == .all, action: { model.show(.all) }) {
                    EnsoMark().frame(width: 12, height: 12)
                    Text("All").bold()
                    Text("\(agents.count)").foregroundStyle(Color(Theme.muted))
                    if model.waiting > 0 {
                        Text("\(model.waiting)").bold().foregroundStyle(Color(Theme.ink))
                            .padding(.horizontal, 6).background(Capsule().fill(Color(Theme.coral)))
                            .help("Panes waiting for you")
                    }
                }
                ForEach(agents) { item in
                    let selected = model.shown == .pane(item.id)
                    TabButton(selected: selected, action: { model.show(tab: item.id) }) {
                        StateDot(state: model.bus.info(item.name)?.state)
                        Text(item.name).font(.system(.callout, design: .monospaced)).fontWeight(selected ? .bold : .regular)
                        if let info = model.bus.info(item.name), !info.label.isEmpty { PaneLabel(info: info, compact: true) }
                        if model.finishedUnseen(item) { UnseenMark() }
                    }
                    if let issue = item.issue {
                        Button(issue.id) { model.revealIssue(issue) }
                            .help("Open this item in Bocka")
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
        }
        .font(.callout)
        .background(Paper(tone: Theme.bg, density: 0.6))
        .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.rule)).frame(height: Theme.ruleWidth) }
    }
}

struct UsageStrip: View {
    @EnvironmentObject private var model: AppModel
    let agents: [AppModel.Item]

    private func ink(_ tone: UsageLine.Tone) -> Color {
        tone >= .low ? Color(Theme.coralInk) : tone == .unknown ? Color(Theme.muted) : Color(Theme.ink)
    }

    var body: some View {
        let lines = agents.compactMap { item -> (AppModel.Item, UsageLine)? in
            let info = model.bus.info(item.name)
            guard info?.state != .exited else { return nil }
            return UsageLine.of(item.kind, info?.usage).map { (item, $0) }
        }
        if !lines.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(lines, id: \.0.id) { item, line in
                        HStack(spacing: 7) {
                            Text(item.name).font(.system(.caption, design: .monospaced)).foregroundStyle(Color(Theme.muted))
                            if line.windows.isEmpty {
                                Text(line.tone == .out ? "usage limit reached" : "usage unknown").foregroundStyle(ink(line.tone))
                            }
                            ForEach(line.windows, id: \.name) { window in
                                HStack(spacing: 4) {
                                    Text(window.name).foregroundStyle(Color(Theme.muted))
                                    if let left = window.left {
                                        ZStack(alignment: .leading) {
                                            Capsule().strokeBorder(Color(Theme.line), lineWidth: 1)
                                            Capsule().fill(Color(window.tone >= .low ? Theme.coral : Theme.teal)).frame(width: 34 * CGFloat(left))
                                        }
                                        .frame(width: 34, height: 6)
                                    }
                                    Text(window.amount).fontWeight(window.tone >= .low ? .bold : .medium).foregroundStyle(ink(window.tone))
                                }
                            }
                            if let reset = line.reset, line.tone >= .low { Text("back \(reset)").foregroundStyle(Color(Theme.coralInk)) }
                        }
                        .help("\(item.name): \(line.words)")
                        .accessibilityElement(children: .ignore).accessibilityLabel("\(item.name), \(line.words)")
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 5)
            }
            .font(.caption)
            .background(Paper(tone: Theme.surface, density: 0.6))
            .overlay(alignment: .bottom) { Rectangle().fill(Color(Theme.line)).frame(height: 1) }
        }
    }
}

/// A tab as a button: a rounded sheet with a hairline edge, the selected one lifted on the lightest paper
/// in ink with a teal line along its foot, the others muted on the surface and brighter under the pointer.
struct TabButton<Content: View>: View {
    @StateObject private var hover = ViewValue(false)
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
        HStack(spacing: 6, content: content)
            .foregroundStyle(Color(selected ? Theme.ink : Theme.muted))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(shape.fill(Color(selected ? Theme.paper : hover.value ? Theme.surface : Theme.bg)))
            .overlay(shape.stroke(Color(selected ? Theme.rule : Theme.line), lineWidth: 1))
            .overlay(alignment: .bottom) {
                Capsule().fill(Color(selected ? Theme.teal : .clear)).frame(height: 2).padding(.horizontal, 8).padding(.bottom, 1)
            }
            .shadow(color: Color(Theme.ink).opacity(selected ? 0.12 : 0), radius: 1.5, y: 1)
            .contentShape(shape)
            .onHover { hover.value = $0 }
            .onTapGesture(perform: action)
    }
}

/// Panes in a near-square grid.
struct PaneGrid: View {
    let items: [AppModel.Item]

    var body: some View {
        let columns = max(1, Int(Double(items.count).squareRoot().rounded(.up)))
        let rows = stride(from: 0, to: items.count, by: columns).map { Array(items[$0..<min($0 + columns, items.count)]) }
        // Each pane is a card with a gap to the next; the window's paper shows between them.
        VStack(spacing: Theme.paneGap) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(spacing: Theme.paneGap) {
                    ForEach(rows[r]) { item in
                        PaneCell(item: item)
                    }
                }
            }
        }
        .padding(Theme.paneGap)
    }
}

/// What lies outside a card's rounded corners, within its square frame: the four corner pieces. A pane's
/// terminal is an AppKit view, which a SwiftUI clip shape does not cut, so the corners are painted over in
/// the window's colour instead.
struct CardCorners: Shape {
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addPath(Path(roundedRect: rect, cornerRadius: radius, style: .continuous))
        return path
    }
}

/// The name field while a pane is being renamed.
final class RenameForm: ObservableObject {
    @Published var editing = false
    @Published var draft = ""
    @Published var error = ""
}

private final class ActivityForm: ObservableObject {
    @Published var open = false
    @Published var diffs = false
    @Published var summary = ""
    @Published var changes = ""
    @Published var hasSession = false
    @Published var refresh = 0
}

private struct DeshiCommandButton: View {
    @EnvironmentObject private var model: AppModel
    let item: AppModel.Item
    let card: DeshiApproval
    @StateObject private var open = ViewValue(false)

    private func choose(_ choice: DeshiApproval.Choice?) {
        open.value = false
        if model.bus.decide(item.name, card: card.id, choice: choice), choice == nil {
            model.show(.pane(item.id))
        }
    }

    var body: some View {
        Button("Review command") { open.value = true }
            .fixedSize()
            .popover(isPresented: $open.value) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Allow this shell command?").font(.headline)
                    Text(verbatim: "Starting folder  " + (item.directory.isEmpty ? NSHomeDirectory() : item.directory))
                    ScrollView {
                        Text(verbatim: card.preview)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 160)
                    HStack {
                        Spacer()
                        Button("Use terminal") { choose(nil) }
                        Button("Deny") { choose(.deny) }
                        Button("Allow once") { choose(.once) }
                    }
                }
                .lineLimit(nil)
                .padding()
                .frame(width: 500)
            }
    }
}

private struct DeshiActivityButton: View {
    @StateObject private var form = ActivityForm()
    let bus: Bus
    let item: AppModel.Item

    var body: some View {
        Button("Activity") { form.open = true }
            .buttonStyle(.borderless)
            .help("Review this Deshi session and its saved file changes")
            .popover(isPresented: $form.open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(verbatim: form.summary).lineLimit(9)
                    HStack {
                        Text(item.issue == nil ? "Saved file changes" : "Task and changes").bold()
                        Spacer()
                        Toggle("Show diffs", isOn: $form.diffs).disabled(!form.hasSession)
                        Button("Refresh") { form.refresh += 1 }
                    }
                    ScrollView {
                        Text(verbatim: form.changes)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 220)
                }
                .lineLimit(nil)
                .padding()
                .frame(width: 500)
                .onChange(of: form.diffs) { _, _ in form.refresh += 1 }
                .task(id: form.refresh) {
                    guard let review = bus.deshiReview(item.name, issue: item.issue, target: item.runnerTarget) else {
                        form.summary = ""
                        form.changes = "Activity unavailable."
                        form.hasSession = false
                        return
                    }
                    form.summary = review.summary
                    form.hasSession = review.hasSession
                    form.changes = "Reading activity…"
                    let text = await bus.activityDetails(for: review, directory: item.directory, diff: form.diffs)
                    if !Task.isCancelled { form.changes = text }
                }
                .onDisappear {
                    form.diffs = false
                    form.changes = ""
                    form.summary = ""
                    form.hasSession = false
                }
            }
    }
}

struct PaneCell: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var rename = RenameForm()
    let item: AppModel.Item

    /// The name's menu: rename, and the roles of D21.2 for an agent pane.
    @ViewBuilder
    private func nameMenu(_ info: Bus.Info?) -> some View {
        Button("Rename") { startRename() }
        if item.kind.isAgent {
            Divider()
            if info?.role == "coordinator" {
                Button("Stop Being the Coordinator") { model.markCoordinator(nil) }
            } else {
                Button("Make This the Coordinator") { model.markCoordinator(item.name) }
            }
            if info?.role == "worker" {
                let others = model.items.map(\.name).filter { $0 != item.name }
                Menu("May Read") {
                    ForEach(others, id: \.self) { other in
                        Toggle(other, isOn: Binding(
                            get: { model.bus.info(item.name)?.reads.contains(other) ?? false },
                            set: { model.setRead(item.name, of: other, allowed: $0) }))
                    }
                }
            }
        }
    }

    var body: some View {
        let info = model.bus.info(item.name)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                StateDot(state: info?.state)
                if rename.editing {
                    TextField("name", text: $rename.draft)
                        .font(.system(.callout, design: .monospaced))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                        .onSubmit { commitRename() }
                        .onExitCommand { rename.editing = false }
                    if !rename.error.isEmpty {
                        Text(rename.error).font(.caption).foregroundStyle(Color(Theme.coralInk))
                    }
                } else {
                    Text(item.name).font(.system(.callout, design: .monospaced)).bold().foregroundStyle(Color(Theme.ink))
                        .layoutPriority(1)
                        .help("Double-click to rename")
                        .onTapGesture(count: 2) { startRename() }
                        .contextMenu { nameMenu(info) }
                }
                // D15: what the pane says it is working on, beside its name, then what and where it is
                let labelled = !(info?.label.isEmpty ?? true)
                HeaderWords(labelled: labelled) {
                    if let info, labelled { PaneLabel(info: info, compact: false) }
                    Text(info?.kind.title ?? "").foregroundStyle(Color(Theme.muted)).fixedSize()
                    Text(info?.host.isEmpty == false ? info!.host : "local").foregroundStyle(Color(Theme.muted)).fixedSize()
                }
                .layoutPriority(0.5)
                if info?.role == "coordinator" {
                    // D21.2: the owner's coordinator; with one marked, the other agents are workers
                    Text("coordinator").foregroundStyle(Color(Theme.tealInk)).fixedSize()
                        .help("Workers read only what you let them and watch only this pane. Right-click the name to change it.")
                } else if let reads = info?.reads, !reads.isEmpty {
                    Text(reads.count == 1 ? "reads \(reads[0])" : "reads \(reads.count) panes").foregroundStyle(Color(Theme.muted))
                        .fixedSize()
                        .help("A worker that may read \(reads.joined(separator: ", ")), by your grant. Right-click the name to change it.")
                }
                if item.unattended {
                    Text("unattended").foregroundStyle(Color(Theme.coralInk))
                } else if Permissions.unrestricted(item.kind, ticked: item.unrestricted) {
                    // D21.1: a pane that acts without the harness asking first says so
                    Text("unrestricted").foregroundStyle(Color(Theme.coralInk)).fixedSize()
                        .help(item.kind == .pi ? "pi has no permission prompts: it runs its tools without asking"
                                               : "Opened with Skip permission prompts: the agent acts without asking first")
                }
                if let warning = item.runnerTarget?.contextWarning(for: item.kind) {
                    Text(warning).foregroundStyle(Color(Theme.coralInk)).lineLimit(1)
                        .help("Check Pi’s reserveTokens setting or choose a larger context.")
                }
                if item.startedFresh {
                    Text("started fresh").foregroundStyle(Color(Theme.coralInk)).fixedSize()
                        .help("There was no session to resume, so this pane started a new conversation")
                }
                if !item.directory.isEmpty {
                    Text((item.directory as NSString).lastPathComponent).foregroundStyle(Color(Theme.muted))
                        .lineLimit(1).truncationMode(.middle).help(item.directory)
                }
                if let m = info?.model, !m.isEmpty {
                    Text(m).foregroundStyle(Color(Theme.muted)).lineLimit(1).truncationMode(.middle)
                }
                if let notice = info?.activity?.notice, model.bus.approval(item.name) == nil {
                    Text(verbatim: notice).foregroundStyle(Color(Theme.coralInk)).lineLimit(1).help(notice)
                }
                if let progress = info?.progress {
                    Text(progress.summary(maxActive: 40))
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(Color(Theme.tealInk))
                        .lineLimit(1).truncationMode(.tail)
                        .help(progress.active.map { "Tasks \(progress.done)/\(progress.total): \($0)" }
                              ?? "Tasks \(progress.done)/\(progress.total)")
                }
                Spacer(minLength: 4)
                if let note = info?.deliveryNote {
                    Text(note).font(.caption).foregroundStyle(Color(Theme.coralInk))
                }
                if model.finishedUnseen(item) { UnseenMark() }
                if item.kind == .deshi, info?.host.isEmpty == true {
                    if let card = model.bus.approval(item.name) {
                        DeshiCommandButton(item: item, card: card).id(card.id)
                    }
                    DeshiActivityButton(bus: model.bus, item: item)
                }
                Text(model.finishedUnseen(item) ? "finished" : info?.state.rawValue ?? "").font(.caption).foregroundStyle(Color(PaneCell.tone(info?.state)))
                    .fixedSize()
                Button { model.close(item.name) } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Color(Theme.muted))
                    .help("Close \(item.name)")
            }
            .font(.callout)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            // The pane with the keys looks like the selected tab: the lightest paper, a teal line along its foot.
            .background(Paper(tone: model.focusedPane == item.id ? Theme.paper : Theme.surface, density: 0.6))
            .overlay(alignment: .bottom) {
                let focused = model.focusedPane == item.id
                Rectangle().fill(Color(focused ? Theme.teal : Theme.line)).frame(height: focused ? Theme.ruleWidth : 1)
            }
            // Drag a header onto another pane and the two swap places.
            .onDrag { NSItemProvider(object: item.name as NSString) }
            InsetTerminalHost(view: item.view)
        }
        // The card: its corners are rounded off in the window's colour, and its edge is drawn over them.
        // Coral around the whole pane while it waits for the owner; teal for the pane with the keys.
        .overlay {
            CardCorners(radius: Theme.paneCorner).fill(Color(Theme.bg), style: FillStyle(eoFill: true)).allowsHitTesting(false)
        }
        .overlay {
            let waiting = info?.state == .prompt
            RoundedRectangle(cornerRadius: Theme.paneCorner, style: .continuous)
                .strokeBorder(Color(waiting ? Theme.coral : model.focusedPane == item.id ? Theme.teal : Theme.rule),
                              lineWidth: waiting ? 3 : 1)
                .allowsHitTesting(false)
        }
        .onDrop(of: [.plainText], isTargeted: nil) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                guard let dragged = object as? String else { return }
                DispatchQueue.main.async { model.swap(dragged, with: item.name) }
            }
            return true
        }
    }

    private func startRename() {
        rename.draft = item.name
        rename.error = ""
        rename.editing = true
    }

    private func commitRename() {
        if let problem = model.rename(item.name, to: rename.draft) {
            rename.error = problem
        } else {
            rename.editing = false
            DispatchQueue.main.async { item.view.window?.makeFirstResponder(item.view) }
        }
    }

    /// The state word: the brand's three accents, in the tones that read as text.
    static func tone(_ state: PaneState?) -> NSColor {
        switch state {
        case .idle: return Theme.tealInk
        case .running: return Theme.blue
        case .prompt, .exited: return Theme.coralInk
        case .starting, .none: return Theme.muted
        }
    }

    /// The state dot: teal idle, blue running, coral at a prompt. A fill, so it keeps the brighter tones.
    static func fill(_ state: PaneState?) -> NSColor {
        switch state {
        case .idle: return Theme.stateIdle
        case .running: return Theme.stateRunning
        case .prompt: return Theme.coral
        case .exited: return Theme.stateExited
        case .starting, .none: return Theme.muted
        }
    }
}

/// The state as a shape, so it reads without the colour: a dot idle, a triangle running, a mark on a coral
/// disc at a prompt, a dashed ring while starting, a hollow ring when exited. The pointer names it.
struct StateDot: View {
    let state: PaneState?

    var body: some View {
        let color = Color(PaneCell.fill(state))
        Group {
            switch state {
            case .idle:
                Circle().fill(color).frame(width: 9, height: 9)
            case .running:
                Triangle().fill(color).frame(width: 9, height: 10)
            case .prompt:
                ZStack {
                    Circle().fill(color)
                    Text("!").font(.system(size: 10, weight: .black)).foregroundStyle(Color(Theme.ink))
                }
                .frame(width: 12, height: 12)
            case .exited:
                Circle().stroke(color, lineWidth: 1.5).frame(width: 9, height: 9)
            case .starting, .none:
                Circle().stroke(color, style: StrokeStyle(lineWidth: 1.5, dash: [2, 2])).frame(width: 9, height: 9)
            }
        }
        .frame(width: 12, height: 12)
        .help(state?.rawValue ?? "")
    }
}

/// D15: a pane's own label, in a hairline capsule beside its name. Idle with a label for `idleFlagAfter`
/// or more, it turns coral and says for how long, so a pane that stopped while holding work stands out.
struct PaneLabel: View {
    let info: Bus.Info
    /// The tab's: a shorter label.
    let compact: Bool

    /// A tab has less room: a long label ends in an ellipsis there, and the pointer shows all of it.
    static func shown(_ label: String, compact: Bool) -> String {
        let room = compact ? 16 : Bus.maxLabelLength
        return label.count > room ? String(label.prefix(room - 1)) + "\u{2026}" : label
    }

    static func minutes(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        return m >= 60 ? "\(m / 60)h \(m % 60)m" : "\(m)m"
    }

    var body: some View {
        let flagged = info.idleFlag != nil
        let shape = Capsule(style: .continuous)
        HStack(spacing: 4) {
            Text(PaneLabel.shown(info.label, compact: compact)).font(.system(.caption, design: .monospaced))
                .foregroundStyle(Color(flagged ? Theme.coralInk : Theme.ink))
                .lineLimit(1).truncationMode(.tail)
            if let idle = info.idleFlag {
                Text("idle \(PaneLabel.minutes(idle))").font(.caption).bold()
                    .foregroundStyle(Color(Theme.coralInk)).fixedSize()
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(shape.fill(Color(flagged ? Theme.coral : Theme.paper).opacity(flagged ? 0.18 : 1)))
        .overlay(shape.stroke(Color(flagged ? Theme.coral : Theme.rule), lineWidth: 1))

        .help(info.idleFlag.map { "Idle for \(PaneLabel.minutes($0)) while labelled \(info.label): it may have stopped with work in hand" }
              ?? info.label)
    }
}

/// What a header says about a pane after its name: its label first, which gives way by truncating, then
/// short words that each show whole while they fit after it and are left out after that, never a sliver.
/// It takes only the width of what it shows, so nothing it leaves out leaves a gap.
struct HeaderWords: Layout {
    var spacing: CGFloat = 8
    /// The first subview is the label, which may shrink.
    var labelled: Bool

    private func layout(_ subviews: Subviews, in width: CGFloat?) -> [CGSize?] {
        var sizes: [CGSize?] = []
        var used: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let gap: CGFloat = sizes.contains { $0 != nil } ? spacing : 0
            let ideal = subview.sizeThatFits(.unspecified)
            if index == 0, labelled {
                let room = width.map { max(0, $0) } ?? ideal.width
                let size = subview.sizeThatFits(ProposedViewSize(width: min(ideal.width, room), height: nil))
                sizes.append(size)
                used = size.width
            } else if width.map({ used + gap + ideal.width <= $0 + 0.5 }) ?? true {
                sizes.append(ideal)
                used += gap + ideal.width
            } else {
                sizes.append(nil)
            }
        }
        return sizes
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let shown = layout(subviews, in: proposal.width).compactMap { $0 }
        let width = shown.reduce(0) { $0 + $1.width } + spacing * CGFloat(max(0, shown.count - 1))
        return CGSize(width: width, height: shown.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, size) in zip(subviews, layout(subviews, in: bounds.width)) {
            guard let size else {
                // Out of sight: what does not fit is not drawn at all.
                subview.place(at: CGPoint(x: -100_000, y: bounds.midY), anchor: .leading, proposal: .unspecified)
                continue
            }
            subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(size))
            x += size.width + spacing
        }
    }
}

/// A turn that finished and has not been viewed.
struct UnseenMark: View {
    var body: some View {
        Circle().fill(Color(Theme.tealInk)).frame(width: 6, height: 6).help("Finished, not yet seen")
    }
}

/// A triangle pointing right, as on a play button.
private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
    }
}

struct TerminalHost: NSViewRepresentable {
    let view: TerminalPane
    func makeNSView(context: Context) -> TerminalPane { view }
    func updateNSView(_ nsView: TerminalPane, context: Context) {}
}

/// A pane's terminal set in from its card's edges by `Theme.terminalInset`. The inset is painted in the
/// terminal's own ground (the paper with the keys, one step down while dimmed) and follows it as it changes.
struct InsetTerminalHost: NSViewRepresentable {
    let view: TerminalPane
    func makeNSView(context: Context) -> TerminalInset { TerminalInset(pane: view) }
    func updateNSView(_ nsView: TerminalInset, context: Context) {
        // A view has one superview: take the terminal back if another host had it meanwhile.
        if view.superview !== nsView { nsView.adopt(view) }
    }
}

/// The container behind `InsetTerminalHost`: the terminal as its one subview, framed by the inset.
final class TerminalInset: NSView {
    private(set) var pane: TerminalPane

    init(pane: TerminalPane) {
        self.pane = pane
        super.init(frame: .zero)
        wantsLayer = true
        adopt(pane)
    }

    required init?(coder: NSCoder) { nil }

    func adopt(_ view: TerminalPane) {
        pane = view
        addSubview(view)
        paint(view.nativeBackgroundColor)
        view.onGround = { [weak self] ground in self?.paint(ground) }
        needsLayout = true
    }

    private func paint(_ ground: NSColor) { layer?.backgroundColor = ground.cgColor }

    override func layout() {
        super.layout()
        let inset = Theme.terminalInset
        pane.frame = NSRect(x: inset.left, y: inset.bottom,
                            width: max(0, bounds.width - inset.left - inset.right),
                            height: max(0, bounds.height - inset.top - inset.bottom))
    }
}

/// The plus button's picker: Claude, Codex, pi or Antigravity, an optional host and an optional name.
final class PickerForm: ObservableObject {
    /// The agent chosen in the segmented control; Open starts it.
    @Published var kind: HarnessKind = .claude
    /// "Skip permission prompts" (D21.1): the agent acts without asking. Unticked on a fresh install; the
    /// picker starts each harness with the tick the owner last opened it with.
    @Published var unrestricted = false
    @Published var unattended = false
    @Published var host = ""
    @Published var name = ""
    @Published var folder = ""
    @Published var error = ""
}

/// A section of the picker: a rounded sheet of the lightest paper with a hairline edge, as System Settings
/// groups its rows.
struct Card<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 10, content: content)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(shape.fill(Color(Theme.paper)))
            .overlay(shape.stroke(Color(Theme.line), lineWidth: 1))
    }
}

/// A field with the values used before behind a clock at its right edge (hosts, folders): typed once.
struct RecentField: View {
    let prompt: String
    @Binding var text: String
    let recents: [String]
    var shown: (String) -> String = { $0 }

    var body: some View {
        TextField(prompt, text: $text)
            .textFieldStyle(.roundedBorder)
            .overlay(alignment: .trailing) {
                if !recents.isEmpty {
                    Menu {
                        ForEach(recents, id: \.self) { value in Button(shown(value)) { text = value } }
                    } label: {
                        Image(systemName: "clock.arrow.circlepath").foregroundStyle(Color(Theme.muted))
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .padding(.trailing, 4)
                    .help("Used before")
                }
            }
    }
}

struct PickerSheet: View {
    @EnvironmentObject private var model: AppModel
    @StateObject private var form = PickerForm()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                EnsoMark().frame(width: 22, height: 22)
                Text("New terminal").font(.headline).foregroundStyle(Color(Theme.ink))
            }
            // The coding agent and where it runs, with Open and Cancel. Runner on this Mac and on SSH hosts is started
            // from the Runner tab: this sheet only opens terminals.
            Card {
                FlatSegments(options: HarnessKind.pickable.map { ($0, $0.title) }, selection: $form.kind)
                    .accessibilityLabel("Coding agent")
                let remote = !form.host.trimmingCharacters(in: .whitespaces).isEmpty
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        label("Host")
                        RecentField(prompt: "This Mac", text: $form.host, recents: model.recentHosts)
                    }
                    GridRow {
                        label("Folder")
                        HStack(spacing: 6) {
                            // The folder panel and the recent folders are this Mac's; on a host, type the path as it is there.
                            RecentField(prompt: remote ? "Its home folder on that host" : "Your home folder", text: $form.folder,
                                        recents: remote ? [] : model.recentFolders, shown: { ($0 as NSString).lastPathComponent })
                            Button("Choose") { if let path = AppModel.chooseFolder() { form.folder = path } }
                                .buttonStyle(.quiet)
                                .disabled(remote)
                        }
                    }
                    GridRow {
                        label("Name")
                        TextField("\(form.kind.rawValue)-1", text: $form.name).textFieldStyle(.roundedBorder)
                    }
                    GridRow {
                        Color.clear.frame(width: 1, height: 1).gridCellUnsizedAxes(.vertical)
                        // pi has no prompts to skip: the box shows how it runs and cannot be changed
                        Toggle("Skip permission prompts",
                               isOn: form.unattended ? .constant(false) : (Permissions.canAsk(form.kind) ? $form.unrestricted : .constant(true)))
                            .toggleStyle(.checkbox)
                            .disabled(!Permissions.canAsk(form.kind) || form.unattended)
                    }
                    if form.kind == .deshi {
                        GridRow {
                            Color.clear.frame(width: 1, height: 1)
                            Toggle("Unattended worker (auto tools, refuse prompts)", isOn: $form.unattended)
                                .toggleStyle(.checkbox)
                        }
                    }
                }
                // what the tickbox does, in plain words; below the grid, where wrapped text measures right
                Text(Permissions.note(form.kind))
                    .font(.caption).foregroundStyle(Color(Theme.muted))
                    .fixedSize(horizontal: false, vertical: true)
                // For Pi and Deshi: which Runner the pane will use. Text, not a control: Runner is set up in its tab.
                let runnerLine = model.pickerRunnerLine(kind: form.kind, host: form.host)
                if !runnerLine.isEmpty {
                    Text(runnerLine)
                        .font(.caption).foregroundStyle(Color(Theme.muted))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !form.error.isEmpty {
                    Text(form.error).font(.caption).foregroundStyle(Color(Theme.coralInk))
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { model.picking = false }.keyboardShortcut(.cancelAction).buttonStyle(.quiet)
                    Button("Open") { add(form.kind) }
                        .buttonStyle(.primary)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .font(.callout)
        .padding(20)
        .frame(width: 540)
        .background(Paper(tone: Theme.surface, density: 0.6))
        .onAppear { form.unrestricted = model.unrestrictedKinds.contains(form.kind) }
        // each agent starts with the tick it was last opened with (D21.1)
        .onChange(of: form.kind) { _, kind in form.unattended = false; form.unrestricted = model.unrestrictedKinds.contains(kind) }
    }

    private func label(_ text: String) -> some View {
        Text(text).foregroundStyle(Color(Theme.muted)).gridColumnAlignment(.trailing)
    }

    private func add(_ kind: HarnessKind) {
        let ticked = Permissions.canAsk(kind) && form.unrestricted && !form.unattended
        if let problem = model.addPane(kind: kind, host: form.host, name: form.name, directory: form.folder, unrestricted: ticked, unattended: kind == .deshi && form.unattended) {
            form.error = problem
        } else {
            if Permissions.canAsk(kind) { model.rememberTick(kind, ticked, unattended: form.unattended) }
            model.picking = false
        }
    }
}
