import AppKit
import SwiftUI
import XHSCore

// The Runner tab of the Mac window: the card at the top, and the advanced controls below it. Every word and
// fraction is the core's (`RunnerTab`, `RunnerLocalView`); this file only draws them.

/// What the Runner tab shows: Refresh beside the status and the rows the core made. The rows are plain text, drawn as
/// they are: nothing in them is read as markup, whatever the control program said. Nothing here asks by
/// itself: the tab asks when it is opened (`AppModel.show`) and when Refresh is pressed.
struct RunnerRows: View {
    @EnvironmentObject private var model: AppModel
    /// The advanced controls are open: they open by themselves when a press there brings rows back.
    @StateObject private var advanced = ViewValue(false)

    var body: some View {
        GeometryReader { bounds in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let card = model.runnerLocal { RunnerCard(card: card, width: bounds.size.width) }
                    DisclosureGroup(isExpanded: $advanced.value) { advancedRows } label: { Text("Developer/advanced options").bold() }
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
                    Button(model.runnerGroups.isEmpty ? "Manage server settings" : "Refresh server settings") { model.runnerTab?.manage() }
                        .help("Connect to the local supervisor, starting it if needed")
                    Button("Start default model") { model.runnerTab?.startPrimary() }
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

/// The card at the top of the Runner tab, in the Studio layout: Primary's header, a meter card for each memory pool
/// and the disk, the model setup with Runner's estimated load, and the list of local models. Every word and fraction
/// is the core's (`RunnerLocalView.Studio`); this only places them, as plain text.
struct RunnerCard: View {
    @EnvironmentObject private var model: AppModel
    let card: RunnerLocalView
    let width: CGFloat
    /// Runner's answer in full is folded until opened.
    @StateObject private var details = ViewValue(false)

    private typealias Studio = RunnerLocalView.Studio

    private func ink(_ tone: RunnerLocalView.Line.Tone) -> Color {
        switch tone {
        case .plain: return Color(Theme.ink)
        case .muted: return Color(Theme.muted)
        case .warn: return Color(Theme.coralInk)
        }
    }

    private func ink(_ mood: Studio.Mood) -> Color {
        switch mood {
        case .good: return Color(Theme.tealInk)
        case .plain: return Color(Theme.ink)
        case .muted: return Color(Theme.muted)
        case .warn: return Color(Theme.coralInk)
        }
    }

    private func line(_ line: RunnerLocalView.Line, small: Bool = false) -> some View {
        Text(verbatim: line.text)
            .font(small ? .caption : .body)
            .foregroundStyle(ink(line.tone))
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(Theme.surface)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(Theme.line)))
    }

    private func heading(_ text: String, aside: String, mood: Studio.Mood = .muted) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(verbatim: text).bold()
            Spacer()
            Text(verbatim: aside).font(.caption).foregroundStyle(ink(mood))
        }
    }

    private func caption(_ text: String) -> some View {
        Text(verbatim: text).font(.caption).bold().kerning(1).foregroundStyle(Color(Theme.muted))
    }

    var body: some View {
        let studio = card.studio
        VStack(alignment: .leading, spacing: 12) {
            panel {
                HStack(spacing: 12) {
                    cube(selected: false).font(.title2)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Text(verbatim: studio.header.title).font(.title2).bold()
                            if let state = studio.header.state {
                                Text(verbatim: state).font(.caption).bold()
                                    .padding(.horizontal, 8).padding(.vertical, 2)
                                    .background(Capsule().fill(ink(studio.header.mood).opacity(0.14)))
                                    .foregroundStyle(ink(studio.header.mood))
                            }
                        }
                        Text(verbatim: studio.header.detail).foregroundStyle(Color(Theme.muted))
                    }
                    Spacer()
                    ForEach(studio.playback, id: \.id) { action in
                        Button(action.title) { model.runnerTab?.localAction(action.id) }
                            .buttonStyle(.quiet)
                            .disabled(!action.enabled || model.runnerLooking)
                            .help(action.id == "play" ? "Resume the paused server or start Primary" :
                                "Release memory after active requests finish. Play to resume.")
                    }
                    Button("Refresh") { model.runnerTab?.look() }
                        .help("Look again. It starts nothing")
                        .buttonStyle(.quiet)
                        .disabled(model.runnerLooking)
                }
            }
            let columns = width >= 740 ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(spacing: 10))
            columns {
                ForEach(Array(studio.meters.enumerated()), id: \.offset) { _, meter in
                    panel { meterCard(meter) }
                }
            }
            if let note = card.readingsNote { line(note) }
            columns {
                VStack(spacing: 10) {
                    panel { setup(studio.setup, wide: width >= 1080) }
                    if let command = studio.command {
                        panel {
                            VStack(alignment: .leading, spacing: 8) {
                                heading("LAUNCH COMMAND", aside: "Preview")
                                Text(verbatim: command)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(verbatim: studio.commandNote).font(.caption).foregroundStyle(Color(Theme.muted))
                            }
                        }
                    }
                    panel {
                        VStack(alignment: .leading, spacing: 8) {
                            caption("RUNNER TELEMETRY")
                            ScrollView(.vertical) {
                                Text(verbatim: studio.diagnostics)
                                    .font(.system(.caption, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .frame(height: 190)
                        }
                    }
                }
                panel { models(studio) }
            }
        }
    }

    private func meterCard(_ meter: Studio.Meter) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: meter.title == "Disk" ? "internaldrive" : meter.title.hasPrefix("VRAM") ? "memorychip" : "cpu")
                    .foregroundStyle(Color(Theme.muted))
                heading(meter.title, aside: meter.total ?? "")
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(verbatim: meter.figure ?? "–").font(.system(size: 26, weight: .semibold))
                Text(verbatim: meter.figure == nil ? "not available" : meter.unit).foregroundStyle(Color(Theme.muted))
            }
            RunnerStudioMeter(meter: meter).frame(height: 10)
            HStack(spacing: 12) {
                ForEach(Array(meter.legend.enumerated()), id: \.offset) { _, item in
                    HStack(spacing: 4) {
                        Circle().fill(item.part == .runner ? Color(Theme.tealInk) : Color(Theme.rule)).frame(width: 7, height: 7)
                        Text(verbatim: item.text).font(.caption).foregroundStyle(Color(Theme.muted))
                    }
                }
            }
            ForEach(Array(meter.notes.enumerated()), id: \.offset) { _, note in line(note, small: true) }
        }
    }

    private func setup(_ setup: Studio.Setup, wide: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack { Image(systemName: "slider.horizontal.3"); caption("MODEL SETUP") }
            let browser = card.studio.browser
            if let title = browser.selection {
                let fields = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(spacing: 8))
                fields {
                    VStack(alignment: .leading, spacing: 6) {
                        heading("Model", aside: setup.modelHint, mood: setup.modelMood)
                        if browser.discover, browser.variants.count > 1 {
                            Picker("File size", selection: Binding(get: { browser.selected ?? "" },
                                                                  set: { model.runnerTab?.browse("variant", $0) })) {
                                ForEach(browser.variants, id: \.id) { option in Text(verbatim: option.title).tag(option.id) }
                            }.pickerStyle(.menu).labelsHidden()
                        } else {
                            Text(verbatim: title).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(maxWidth: .infinity)
                    VStack(alignment: .leading, spacing: 6) {
                        heading("Context", aside: setup.contextHint)
                        Picker("Context", selection: Binding(get: { browser.discover ? browser.context : card.context }, set: {
                            if browser.discover { model.runnerTab?.browse("onlineContext", $0) }
                            else { model.runnerTab?.chooseContext($0) }
                        })) {
                            ForEach(browser.discover ? browser.contexts : card.contexts, id: \.id) { option in
                                Text(verbatim: option.title).tag(option.id)
                            }
                        }.pickerStyle(.menu).labelsHidden()
                    }.frame(maxWidth: .infinity)
                }
                Text(verbatim: setup.explanation).font(.callout).foregroundStyle(Color(Theme.muted))
                heading("Estimated load", aside: setup.tilesNote)
                HStack(spacing: 10) {
                    ForEach(Array(setup.tiles.enumerated()), id: \.offset) { _, tile in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: tile.title).font(.caption).foregroundStyle(Color(Theme.muted))
                            Text(verbatim: tile.figure).font(.system(.title3, design: .monospaced)).bold()
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 8).fill(Color(Theme.paper)))
                    }
                }
            }
            ForEach(Array(setup.warnings.enumerated()), id: \.offset) { _, warning in line(warning) }
            HStack {
                Text(verbatim: setup.status).foregroundStyle(ink(setup.statusMood))
                Spacer()
                if let main = setup.primary {
                    Button(main.title) { model.runnerTab?.localAction(main.id) }.buttonStyle(.primary).disabled(!main.enabled)
                }
            }
            if !setup.details.isEmpty {
                DisclosureGroup(isExpanded: $details.value) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(setup.details.enumerated()), id: \.offset) { _, detail in line(detail, small: true) }
                    }
                } label: { Text("Fit details").font(.callout) }
            }
            if !setup.more.isEmpty {
                HStack {
                    ForEach(setup.more, id: \.id) { action in
                        Button(action.title) { model.runnerTab?.localAction(action.id) }.disabled(!action.enabled)
                    }
                }
                .buttonStyle(.quiet)
            }
            if !browser.discover {
                if let note = card.note { line(.init(note, tone: .muted), small: true) }
                ForEach(Array(card.receipt.enumerated()), id: \.offset) { _, text in line(.init(text)) }
            }
        }
    }

    private func cube(selected: Bool) -> some View {
        Image(systemName: "cube")
            .foregroundStyle(selected ? Color.white : Color(Theme.tealInk))
            .frame(width: 36, height: 36)
            .background(RoundedRectangle(cornerRadius: 9).fill(selected ? Color(Theme.tealInk) : Color(Theme.tealInk).opacity(0.1)))
            .accessibilityHidden(true)
    }

    private func cardAction(_ action: RunnerLocalView.Action) -> some View {
        Button(action.title) { model.runnerTab?.localAction(action.id) }
            .buttonStyle(.quiet)
            .disabled(!action.enabled)
    }

    private func models(_ studio: Studio) -> some View {
        let browser = studio.browser
        return VStack(alignment: .leading, spacing: 8) {
            Picker("Models", selection: Binding(get: { browser.discover ? "discover" : "local" },
                                                set: { model.runnerTab?.browse("tab", $0) })) {
                ForEach(browser.tabs, id: \.id) { tab in Text(verbatim: tab.title).tag(tab.id) }
            }.pickerStyle(.segmented).labelsHidden()
            TextField("Search models or publishers", text: Binding(get: { browser.search }, set: { model.runnerTab?.browse("search", $0) }))
            Picker("Type", selection: Binding(get: { browser.family }, set: { model.runnerTab?.browse("family", $0) })) {
                ForEach(browser.families, id: \.id) { item in Text(verbatim: item.title).tag(item.id) }
            }.pickerStyle(.segmented)
            Picker("Order", selection: Binding(get: { browser.order }, set: { model.runnerTab?.browse("order", $0) })) {
                ForEach(browser.orders, id: \.id) { item in Text(verbatim: item.title).tag(item.id) }
            }
            ForEach(studio.transfers, id: \.id) { item in
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: item.title).bold()
                    if let fraction = item.fraction { ProgressView(value: fraction) }
                    Text(verbatim: item.detail).font(.caption)
                }
            }
            if let notice = studio.downloadNotice { Text(verbatim: notice) }
            ForEach(browser.transfers, id: \.id) { item in cardAction(item) }
            if browser.discover { discovery(browser) }
            else { onDevice(studio) }
        }
    }

    private func openFolder(_ folder: URL) {
        var directory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &directory) && directory.boolValue
        if exists && NSWorkspace.shared.open(folder) { return }
        let alert = NSAlert()
        alert.messageText = "Could not open folder"
        let reason = exists ? "Finder could not open this folder." : "The folder is missing or inaccessible. Check the path and refresh local models."
        alert.informativeText = folder.path + "\n\n" + reason
        alert.runModal()
    }

    private func onDevice(_ studio: Studio) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let analyze = studio.browser.analyze { cardAction(analyze) }
            heading("ON DEVICE", aside: studio.modelsCount)
            modelRows(studio.models)
            if let folder = studio.modelFolder {
                Button("Open selected model folder") { openFolder(folder) }.help(folder.path)
            }
            if let folder = studio.cacheFolder, folder != studio.modelFolder {
                Button("Open download cache") { openFolder(folder) }.help(folder.path)
            }
            if studio.browser.analyze != nil {
                Button("Link existing GGUF…") {
                    let panel = NSOpenPanel()
                    panel.title = "Link GGUF in place"
                    panel.prompt = "Link file"
                    if panel.runModal() == .OK, let url = panel.url {
                        model.runnerTab?.browse("import", url.path)
                    }
                }
            }
            if let notice = studio.linkNotice { Text(verbatim: notice) }
            if studio.models.isEmpty, let note = card.modelsNote { line(note) }
            if studio.models.isEmpty && !card.models.isEmpty { Text("No matches. Try a different name or filter.") }
            if studio.browser.family != "All" { Text("Analyze local files to identify unknown model types.").font(.caption) }
        }
    }

    private func discovery(_ browser: Studio.Browser) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading("DISCOVER", aside: browser.count)
            if browser.rows.isEmpty { Text("No matches. Try a different name or filter.") }
            Text(verbatim: browser.hint).font(.caption)
            ForEach(browser.checks, id: \.id) { item in cardAction(item) }
            if let notice = browser.notice { Text(verbatim: notice) }
            if !browser.rows.isEmpty {
                ScrollView(.vertical) {
                    modelRows(browser.rows)
                }
                .frame(height: min(340, CGFloat(browser.rows.count) * 70))
                .id(browser.scrollKey)
            }
        }
    }

    private func modelRows(_ rows: [Studio.Model]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rows, id: \.id) { item in
                Button { model.runnerTab?.chooseModel(item.id) } label: {
                    HStack(spacing: 10) {
                        cube(selected: item.selected)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: item.title).bold().foregroundStyle(item.selected ? Color(Theme.tealInk) : Color(Theme.ink))
                            Text(verbatim: item.detail).font(.caption)
                                .foregroundStyle(item.mood == .warn ? Color(Theme.coralInk) : Color(Theme.muted))
                        }
                        Spacer()
                        Text(verbatim: item.size).font(.caption).foregroundStyle(Color(Theme.muted)).fixedSize()
                        Image(systemName: item.selected ? "checkmark" : "arrow.right")
                            .foregroundStyle(item.selected ? Color(Theme.tealInk) : Color(Theme.muted))
                    }
                    .padding(8)
                    .contentShape(Rectangle())
                    .background(RoundedRectangle(cornerRadius: 10).fill(item.selected ? Color(Theme.tealInk).opacity(0.12) : Color.clear))
                }
                .buttonStyle(.plain)
            }

        }
    }
}

/// One pool's meter: measured use from the left (Runner's share teal, the rest in the rule colour) on a track,
/// Runner's estimate for the choice as a dashed outline from where the use ends (coral when Runner's fit says it does
/// not fit, with a mark where it runs past the end), and a pool without numbers as an empty dashed track.
private struct RunnerStudioMeter: View {
    let meter: RunnerLocalView.Studio.Meter

    var body: some View {
        Canvas { context, size in
            let track = Path(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: size.height / 2)
            guard !meter.segments.isEmpty else {
                context.stroke(track, with: .color(Color(Theme.rule)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                return
            }
            context.fill(track, with: .color(Color(Theme.line)))
            context.clip(to: track)
            var x: CGFloat = 0
            for segment in meter.segments {
                let width = min(size.width - x, size.width * max(0, segment.fraction))
                let ink = segment.part == .runner ? Color(Theme.tealInk) : Color(Theme.rule)
                context.fill(Path(CGRect(x: x, y: 0, width: width, height: size.height)), with: .color(ink))
                x += width
            }
            if let estimate = meter.estimate {
                let width = size.width * max(0, estimate)
                let end = min(size.width, x + width)
                let ink = Color(meter.estimateFits ? Theme.tealInk : Theme.coralInk)
                let outline = CGRect(x: x + 0.75, y: 0.75, width: max(1, end - x - 1.5), height: size.height - 1.5)
                context.stroke(Path(outline), with: .color(ink), style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                if x + width > size.width {
                    context.fill(Path(CGRect(x: size.width - 3, y: 0, width: 3, height: size.height)), with: .color(Color(Theme.coral)))
                }
            }
        }
    }
}
