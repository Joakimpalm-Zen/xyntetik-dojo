import Foundation

/// The card at the top of the Runner tab: this computer's memory, the models it can run without a download, the
/// context, and what Runner's fit says a start of the selection would take. Every word and every fraction a shell
/// shows is made here, the same on every system; a shell only draws them.
///
/// Three kinds of figure are kept apart, in the words and in the drawing: a reading (measured now, or stale with
/// its age), an estimate (Runner's fit, against the memory free when it was asked), and what is not available (with
/// the reason, and no number). Nothing here asks the controller: `RunnerTab` does, and only when it is told to.
public struct RunnerLocal: Sendable {
    // MARK: what the controller answered

    /// A context as a profile or the tab holds it: Runner's choice at each start, or a number of tokens.
    public enum Context: Equatable, Hashable, Sendable, Decodable {
        case auto
        case tokens(Int)

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let word = try? value.decode(String.self) {
                guard word == "auto" else { throw DecodingError.dataCorruptedError(in: value, debugDescription: "auto or a number") }
                self = .auto
            } else {
                self = .tokens(try value.decode(Int.self))
            }
        }

        /// The option's id in a shell's list.
        public var id: String {
            switch self {
            case .auto: return "auto"
            case .tokens(let n): return String(n)
            }
        }

        public init?(id: String) {
            if id == "auto" { self = .auto; return }
            guard let n = Int(id), n > 0, n <= Int(Int32.max) else { return nil }
            self = .tokens(n)
        }
    }

    /// `model.choices`: the models this computer can run without a download.
    struct Choices: Decodable, Sendable, Equatable {
        struct Model: Decodable, Sendable, Equatable {
            let path: String
            let name: String?
            let repo: String?
            let bytes: UInt64?
            let parts: Int?
            let complete: Bool
            let in_cache: Bool
            let profiles: [String]
        }
        struct Profile: Decodable, Sendable, Equatable {
            let profile_id: String
            let path: String?
            let context: Context?
            let kv: String?
            let error: String?
        }
        let checked_at: String?
        let runner_version: String?
        let free_disk_bytes: UInt64?
        let models: [Model]
        let profiles: [Profile]
        let errors: [String]
    }

    /// `fit.preview`: what a start of one choice would take now, in Runner's own answer.
    struct Preview: Decodable, Sendable {
        struct Chosen: Decodable, Sendable, Equatable {
            let tokens: Int
            let kv: String?
            let may_page: Bool
        }
        struct Step: Decodable, Sendable, Equatable {
            let context: Int?
            let answer: String?
            let kv_format: String?
            let auto_takes: Bool?
        }
        struct Missing: Decodable, Sendable { let message: String }
        struct Fit: Decodable, Sendable {
            struct Refusal: Decodable, Sendable { let message: String? }
            let refusal: Refusal?
        }
        /// One pool's share of an estimate: the parts Runner's fit counts in it.
        struct Need: Decodable, Sendable {
            struct Part: Decodable, Sendable { let code: String; let bytes: Double }
            let memory: String?
            let device: String?
            let parts: [Part]
            var bytes: Double { parts.reduce(0) { $0 + max(0, $1.bytes) } }
        }
        let answer: String
        let checked_at: String?
        let runner_version: String?
        let context: Int?
        let kv_format: String?
        let gpu_layers: Int?
        let layers: Int?
        let chosen: Chosen?
        let trained_context: Int?
        let steps: [Step]
        let estimated_bars: [Need]
        let missing: [Missing]
        let fit: Fit?
    }

    /// Primary as the controller's status has it, for the card's buttons and words.
    struct Primary: Sendable, Equatable {
        /// Primary's profile, nil when it is not set or is a server attached from elsewhere.
        let profile: String?
        /// Something other than a profile is Primary: an attached server, or the local override.
        let elsewhere: String?
        /// The roles' revision, which a change of Primary is checked against.
        let revision: UInt64?
        /// The server running Primary's profile now, by its name.
        let serving: String?
    }

    /// What List models brought: the raw `model.choices` answer, and Primary from the status beside it.
    struct Listed: Sendable, Equatable {
        let choices: Data
        let primary: Primary
    }

    static func decodeChoices(_ data: Data) -> Choices? { try? JSONDecoder().decode(Choices.self, from: data) }

    static func decodePreview(_ data: Data) -> Preview? { try? JSONDecoder().decode(Preview.self, from: data) }

    /// The words the controller program wrote for `machine --json`, as a reading, or why it is none.
    static func machine(_ output: Data, exit: Int32) -> Result<RunnerReadings.Machine, MachineProblem> {
        struct Envelope: Decodable {
            struct Answer: Decodable { let machine: RunnerReadings.Machine }
            let schema: String
            let ok: Bool
            let result: Answer?
        }
        if exit == 2, output.allSatisfy({ [0x20, 0x0A, 0x0D, 0x09].contains($0) }) {
            return .failure(.init(why: "the control program beside this Dojo cannot read memory without a supervisor"))
        }
        guard exit == 0, let envelope = try? JSONDecoder().decode(Envelope.self, from: output),
              envelope.schema == RunnerControl.schema, envelope.ok, let machine = envelope.result?.machine else {
            return .failure(.init(why: "the control program's memory reading is not in the form this Dojo reads"))
        }
        return .success(machine)
    }

    struct MachineProblem: Error { let why: String }

    /// The question `fit.preview` is asked for the choice: the model's own saved profile when one has the context
    /// chosen (its settings are what a start uses), else the file as Save as Primary would save it.
    func question(path: String, context: Context) -> [String: Any] {
        let saved = choices?.models.first { $0.path == path }.flatMap { m in
            choices?.profiles.first { p in m.profiles.contains(p.profile_id) && p.error == nil && p.context == context }
        }
        if let saved { return ["profile_id": saved.profile_id] }
        switch context {
        case .auto: return ["path": path, "context": "auto"]
        case .tokens(let n): return ["path": path, "context": n]
        }
    }

    /// Where the memory figures come from.
    enum Readings: Sendable {
        /// Nothing was read yet.
        case none
        case asking
        /// One reading by the control program, with no supervisor to watch: no Runner share is known.
        case once(RunnerReadings.Machine)
        /// The running supervisor's readings, as they come.
        case live(RunnerReadings)
        /// Why there are none.
        case failed(String)
    }

    /// The preview of one choice: the model's path and the context it was asked at.
    struct Asked: Equatable, Sendable {
        let path: String
        let context: Context
    }

    enum Check: Sendable {
        case none
        case checking(Asked)
        case answer(Asked, Preview)
        case failed(Asked, String)
    }

    // MARK: the card's state, as `RunnerTab` keeps it

    /// The look found a supervisor running: true, none: false, not known: nil.
    var controllerRunning: Bool?
    var readings: Readings = .none
    var choices: Choices?
    var listing = false
    var listProblem: String?
    var primary: Primary?
    /// The model chosen, by its path, and the context. A choice made by the list arriving is no choice of the owner's.
    var model: String?
    var context: Context = .auto
    var check: Check = .none
    /// The answers at `auto` by model path: from Check fits, or a check of one model at `auto`.
    var verdicts: [String: Preview] = [:]
    /// Check fits is under way: how many are done of how many.
    var checkingAll: (done: Int, total: Int)?
    /// What the last press did, in a line or two.
    var receipt: [String] = []
    /// Memory that the CPU and the GPU share: one pool, counted once.
    var unified: Bool

    init(unified: Bool = RunnerLocal.sharedMemory) {
        self.unified = unified
    }

    #if os(macOS)
    static let sharedMemory = true
    #else
    static let sharedMemory = false
    #endif

    /// The preset sizes the controller's automatic context asks about, largest first: none above the model's trained
    /// context, and the trained context itself between them when it is below the largest.
    static let presets = [262_144, 131_072, 65_536, 32_768, 16_384, 8_192, 4_096]

    static func sizes(trained: Int?) -> [Int] {
        var sizes = presets.filter { s in trained.map { s <= $0 } ?? true }
        if let t = trained, t > 0, t < presets[0], !presets.contains(t) { sizes.append(t) }
        return sizes.sorted(by: >)
    }

    // MARK: words

    static func size(_ bytes: Double) -> String { RunnerReadings.Measure.size(bytes) }

    static func tokens(_ n: Int) -> String { String(n) + " tokens" }

    /// Runner's fit answer, as words.
    static func verdict(_ answer: String) -> String {
        switch answer {
        case "fits": return "Fits on this computer"
        case "fits_with_kv": return "Fits with a compressed KV cache"
        case "partial_gpu": return "Fits with some layers on the CPU"
        case "pages": return "Would page from disk"
        case "does_not_fit": return "Does not fit"
        case "will_not_load": return "Will not load"
        case "incomplete": return "Incomplete estimate"
        default: return "Fit unknown"
        }
    }

    /// A short word for a step of the context list.
    static func stepWord(_ answer: String?) -> String {
        switch answer {
        case "fits", "fits_with_kv": return "fits"
        case "partial_gpu": return "some layers on the CPU"
        case "pages": return "would page"
        case "does_not_fit": return "does not fit"
        case "will_not_load": return "will not load"
        default: return "fit unknown"
        }
    }

    private static func clock(_ iso: String?) -> String? {
        guard let iso else { return nil }
        let parser = ISO8601DateFormatter()
        var date = parser.date(from: iso)
        if date == nil {
            parser.formatOptions.insert(.withFractionalSeconds)
            date = parser.date(from: iso)
        }
        guard let date else { return nil }
        let out = DateFormatter()
        out.locale = Locale(identifier: "en_US_POSIX")
        out.dateFormat = "HH:mm"
        return out.string(from: date)
    }

    var selectedModel: Choices.Model? { choices?.models.first { $0.path == model } }

    /// The answer for the choice shown: the last check of exactly that choice, else at Auto the model's answer from
    /// Check fits, which asked the same question. None while that choice is being asked, or when asking it failed.
    var answer: Preview? {
        let current = Asked(path: model ?? "", context: context)
        switch check {
        case .answer(let asked, let preview) where asked == current: return preview
        case .checking(let asked) where asked == current: return nil
        case .failed(let asked, _) where asked == current: return nil
        default: return context == .auto ? model.flatMap { verdicts[$0] } : nil
        }
    }

    /// The answer at `auto` for a model: the latest check at `auto`, else Check fits'.
    func atAuto(_ path: String) -> Preview? {
        if case .answer(let asked, let preview) = check, asked.path == path, asked.context == .auto { return preview }
        return verdicts[path]
    }

    // MARK: the view

    public func view(at now: Date = Date(), controls: Bool = true) -> RunnerLocalView {
        RunnerLocalView(
            status: status(),
            bars: bars(at: now),
            readingsNote: readingsNote(),
            disk: disk(),
            modelsNote: modelsNote(),
            models: modelOptions(),
            model: choices == nil ? nil : model,
            contexts: choices == nil ? [] : contextOptions(),
            context: context.id,
            preview: previewLines(),
            actions: controls ? actions() : [],
            note: note(),
            receipt: receipt.map(RunnerControl.shown)
        )
    }

    func status() -> RunnerLocalView.Line {
        if let primary {
            if let elsewhere = primary.elsewhere { return .init("Primary · " + RunnerControl.shown(elsewhere)) }
            if let profile = primary.profile {
                let name = RunnerControl.shown(profile)
                if let serving = primary.serving { return .init("Primary · " + name + " · serving as " + RunnerControl.shown(serving)) }
                return .init("Primary · " + name + " · not running", tone: .muted)
            }
            return .init("Primary is not set", tone: .muted)
        }
        switch controllerRunning {
        case true?: return .init("Local controller running")
        case false?: return .init("Local controller not running", tone: .muted)
        case nil: return .init("Local controller not checked yet", tone: .muted)
        }
    }

    // MARK: memory

    /// What Runner's servers hold of one pool, from their own bars: the sum when every one is measured; else nil, and
    /// why. Zero with no server running.
    private func runnerShare(_ servers: [RunnerReadings.Server], memory: String, device: String?, single: Bool) -> (Double?, String?) {
        var sum = 0.0
        // A server with no process holds nothing: paused (its memory released), stopped or failed.
        for server in servers where !Self.holdsNothing(server) {
            for bar in server.memory?.bars ?? [] where bar.memory == memory {
                if memory == "vram", !single, let device, let named = bar.device, named != device { continue }
                guard let held = bar.this_runner.bytes() else {
                    return (nil, bar.this_runner.reason.map(RunnerControl.shown) ?? "not measured")
                }
                sum += held
            }
        }
        return (sum, nil)
    }

    static func holdsNothing(_ server: RunnerReadings.Server) -> Bool {
        ["paused", "stopped", "failed"].contains(server.condition.code ?? "")
    }

    /// The estimate for one pool of the current answer.
    private func need(_ memory: String, device: String?, single: Bool) -> Double? {
        guard let answer, answer.answer != "incomplete" else { return nil }
        let matching = answer.estimated_bars.filter { need in
            guard need.memory == memory, !need.parts.isEmpty else { return false }
            if memory == "vram", !single, let device, let named = need.device { return named == device }
            return true
        }
        return matching.isEmpty ? nil : matching.reduce(0) { $0 + $1.bytes }
    }

    private static func reading(_ m: RunnerReadings.Measure) -> Double? {
        guard m.unit == "bytes", ["measured", "stale"].contains(m.state), let v = m.value, v >= 0, v.isFinite else { return nil }
        return v
    }

    func bars(at now: Date) -> [RunnerLocalView.Bar] {
        let machine: RunnerReadings.Machine
        let servers: [RunnerReadings.Server]?
        switch readings {
        case .once(let m): machine = m; servers = nil
        case .live(let r):
            guard let m = r.machine else { return [] }
            machine = m; servers = r.telemetry
        default: return []
        }
        let fits = answer.map { ["fits", "fits_with_kv"].contains($0.answer) } ?? true
        func bar(_ title: String, total: RunnerReadings.Measure, used: Double?, free: Double?, usedText: String,
                 memory: String, device: String?, single: Bool) -> RunnerLocalView.Bar {
            guard let size = Self.reading(total), size > 0, let used, let free else {
                let why = total.text(at: now)
                return .init(title: title, runner: nil, other: 0, estimate: nil, estimateFits: true, drawn: false,
                             lines: [.init(why.hasPrefix("Not available") ? why : "Not available", tone: .muted)])
            }
            var lines: [RunnerLocalView.Line] = []
            let stale = total.state == "stale" ? " · " + total.text(at: now) : ""
            var runner: Double?
            if let servers {
                let (held, why) = runnerShare(servers, memory: memory, device: device, single: single)
                if let held {
                    runner = min(held, used)
                    let who = servers.isEmpty ? "Runner none running" : "Runner " + Self.size(held)
                    lines.append(.init(who + " · other " + Self.size(max(0, used - (runner ?? 0))) + " · available "
                                       + Self.size(free) + " of " + Self.size(size) + stale))
                } else {
                    lines.append(.init("In use " + Self.size(used) + " · available " + Self.size(free) + " of " + Self.size(size) + stale))
                    lines.append(.init("Runner's share not available (" + (why ?? "not measured") + ")", tone: .muted))
                }
            } else {
                lines.append(.init("In use " + Self.size(used) + " · available " + Self.size(free) + " of " + Self.size(size) + stale))
                lines.append(.init("Runner's share not known: no supervisor runs to say what its servers hold", tone: .muted))
            }
            var estimate: Double?
            if let needed = need(memory, device: device, single: single) {
                estimate = needed / size
                lines.append(.init("Selected model ≈ " + Self.size(needed) + " (Runner's estimate against memory free when it was asked)",
                                   tone: fits ? .plain : .warn))
            }
            let usedPart = used / size
            return .init(title: title, runner: runner.map { $0 / size }, other: usedPart - (runner ?? 0) / size,
                         estimate: estimate, estimateFits: fits, drawn: true, lines: lines)
        }
        let ramTotal = machine.ram_total_bytes
        let ramFree = Self.reading(machine.ram_available_bytes)
        let ramUsed = Self.reading(ramTotal).flatMap { t in ramFree.map { max(0, t - min($0, t)) } }
        if unified {
            return [bar("Unified memory", total: ramTotal, used: ramUsed, free: ramFree.map { min($0, Self.reading(ramTotal) ?? $0) },
                        usedText: "", memory: "unified", device: nil, single: true)]
        }
        var out = [bar("RAM", total: ramTotal, used: ramUsed, free: ramFree.map { min($0, Self.reading(ramTotal) ?? $0) },
                       usedText: "", memory: "host_ram", device: nil, single: true)]
        let single = machine.gpus.count <= 1
        for gpu in machine.gpus {
            let name = gpu.name.map(RunnerControl.shown)
            let title = "VRAM" + (name.map { " · " + $0 } ?? "")
            guard let total = gpu.vram_total_bytes else { continue }
            let usedNow = gpu.vram_used_bytes.flatMap(Self.reading)
            let size = Self.reading(total)
            let free = size.flatMap { t in usedNow.map { max(0, t - min($0, t)) } }
            out.append(bar(title, total: total, used: usedNow.map { min($0, size ?? $0) }, free: free, usedText: "",
                           memory: "vram", device: gpu.name, single: single))
        }
        return out
    }

    func readingsNote() -> RunnerLocalView.Line? {
        switch readings {
        case .none: return nil
        case .asking: return .init("Reading this computer's memory…", tone: .muted)
        case .once: return .init("Read once by the control program. Refresh reads again.", tone: .muted)
        case .live(let r) where r.machine == nil: return .init("Waiting for the first reading…", tone: .muted)
        case .live(let r):
            let servers = r.telemetry.map { server -> String in
                let name = RunnerControl.shown(server.name)
                switch server.condition.code {
                case "paused": return name + " paused, holds no memory"
                case "stopped", "failed": return name + " " + (server.condition.code ?? "") + ", holds no memory"
                default: return name + " " + RunnerControl.shown(server.condition.message).lowercased()
                }
            }
            return .init("Live from the local supervisor while this tab is shown"
                         + (servers.isEmpty ? ". No Runner server is managed." : ". Servers: " + servers.joined(separator: " · ") + "."), tone: .muted)
        case .failed(let why): return .init("Memory not available: " + RunnerControl.shown(why), tone: .warn)
        }
    }

    func disk() -> RunnerLocalView.Line? {
        guard let choices else { return nil }
        var parts: [String] = []
        if let m = selectedModel {
            let size = m.bytes.map { Self.size(Double($0)) } ?? "size not known"
            if !m.complete {
                parts.append("Selected model: files missing on disk")
            } else if m.in_cache {
                parts.append("Selected model " + size + " in Runner's download cache, nothing to download")
            } else {
                parts.append("Selected model " + size + " at its own path, nothing to download")
            }
        }
        if let free = choices.free_disk_bytes { parts.append("Runner's cache disk " + Self.size(Double(free)) + " free") }
        return parts.isEmpty ? nil : .init("Disk · " + parts.joined(separator: " · "))
    }

    // MARK: models and contexts

    func modelsNote() -> RunnerLocalView.Line? {
        if listing { return .init("Listing the models on this computer…", tone: .muted) }
        if let listProblem { return .init(RunnerControl.shown(listProblem), tone: .warn) }
        guard let choices else {
            return .init("Models are listed when you press List models. That connects to the local controller, starting it "
                         + "if it is not running. No model is loaded.", tone: .muted)
        }
        var lines: [String] = []
        if choices.models.isEmpty { lines.append("No model on this computer yet. Download one in Advanced controls, Check before download.") }
        lines += choices.errors.map(RunnerControl.shown)
        if let at = Self.clock(choices.checked_at) { lines.append("Listed at " + at + ". Downloaded means the files are complete; it says nothing of fit.") }
        return lines.isEmpty ? nil : .init(lines.joined(separator: " "), tone: choices.errors.isEmpty ? .muted : .warn)
    }

    /// Fits checked first, then not checked, then those that would page or not fit, then those with files missing.
    private func rank(_ m: Choices.Model) -> Int {
        if !m.complete { return 3 }
        guard let p = atAuto(m.path) else { return 1 }
        if p.chosen?.may_page == false, ["fits", "fits_with_kv"].contains(p.answer) { return 0 }
        return p.answer == "incomplete" ? 1 : 2
    }

    func modelWords(_ m: Choices.Model) -> String {
        if !m.complete { return "files missing" }
        guard let p = atAuto(m.path) else { return "fit not checked" }
        if p.answer == "incomplete" { return "fit incomplete" }
        guard let chosen = p.chosen else { return Self.verdict(p.answer).lowercased() }
        if chosen.may_page { return "no preset size fits now" }
        return "fits, Auto " + String(chosen.tokens)
    }

    func modelOptions() -> [RunnerLocalView.Option] {
        guard let choices else { return [] }
        let sorted = choices.models.enumerated().sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            return ra != rb ? ra < rb : a.offset < b.offset
        }
        return sorted.map { _, m in
            var parts = [RunnerControl.shown(m.name ?? URL(fileURLWithPath: m.path).lastPathComponent)]
            parts.append(m.bytes.map { Self.size(Double($0)) } ?? "size not known")
            parts.append(m.complete ? "downloaded" : "incomplete")
            parts.append(modelWords(m))
            if !m.profiles.isEmpty { parts.append("profile " + m.profiles.map(RunnerControl.shown).joined(separator: ", ")) }
            return .init(id: m.path, title: parts.joined(separator: " · "))
        }
    }

    func contextOptions() -> [RunnerLocalView.Option] {
        let known = model.flatMap { atAuto($0) }
        let trained = (answer ?? known)?.trained_context
        var auto = "Auto · largest fitting size"
        if let chosen = known?.chosen {
            auto += chosen.may_page ? " (none fits now: " + String(chosen.tokens) + ", may page)" : " (now " + String(chosen.tokens) + ")"
        }
        var options = [RunnerLocalView.Option(id: "auto", title: auto)]
        var sizes = Self.sizes(trained: trained)
        if case .tokens(let n) = context, !sizes.contains(n) { sizes.append(n); sizes.sort(by: >) }
        for n in sizes {
            var title = String(n)
            if let step = known?.steps.first(where: { $0.context == n }) {
                title += " · " + Self.stepWord(step.answer)
            } else if case .answer(let asked, let p) = check, asked.path == model, asked.context == .tokens(n), let step = p.steps.first {
                title += " · " + Self.stepWord(step.answer)
            }
            if n == trained { title += " · trained context" }
            options.append(.init(id: String(n), title: title))
        }
        return options
    }

    // MARK: the preview

    func previewLines() -> [RunnerLocalView.Line] {
        guard choices != nil, let model else { return [] }
        let name = RunnerControl.shown(selectedModel?.name ?? URL(fileURLWithPath: model).lastPathComponent)
        let asked = Asked(path: model, context: context)
        switch check {
        case .checking(let a) where a == asked:
            return [.init("Asking Runner's fit about " + name + " at " + (context == .auto ? "Auto" : Self.tokens(Int(context.id) ?? 0)) + "…", tone: .muted)]
        case .failed(let a, let why) where a == asked:
            return [.init("Runner's fit could not be asked: " + RunnerControl.shown(why), tone: .warn)]
        default: break
        }
        guard let p = answer else {
            if selectedModel?.complete == false { return [.init("Files of this model are missing, so Runner's fit cannot read it.", tone: .warn)] }
            return [.init("Fit not checked for this choice. Press Check fit, or choose a model or a context.", tone: .muted)]
        }
        var lines: [RunnerLocalView.Line] = []
        let good = ["fits", "fits_with_kv"].contains(p.answer)
        var head = [Self.verdict(p.answer)]
        if let n = p.context { head.append(Self.tokens(n)) }
        if let kv = p.kv_format { head.append("KV " + RunnerControl.shown(kv)) }
        if let on = p.gpu_layers, let all = p.layers { head.append("\(on) of \(all) layers on the GPU") }
        lines.append(.init("Runner's fit · " + head.joined(separator: " · "), tone: good ? .plain : .warn))
        if context == .auto, let chosen = p.chosen {
            if chosen.may_page {
                lines.append(.init("No size fits in memory now. A start would take " + Self.tokens(chosen.tokens)
                                   + (chosen.kv.map { " with KV " + RunnerControl.shown($0) } ?? "") + " and may page from disk, which is slow.",
                                   tone: .warn))
            } else {
                let larger = p.steps.filter { ($0.context ?? 0) > chosen.tokens }.compactMap(\.context).map(String.init)
                var line = "Auto takes " + Self.tokens(chosen.tokens) + ", the largest size that fits"
                line += larger.isEmpty ? "." : " (" + larger.joined(separator: ", ") + " did not)."
                lines.append(.init(line))
            }
            lines.append(.init("Auto is chosen again at each start, from the memory free then.", tone: .muted))
        }
        if case .tokens(let n) = context {
            if let trained = p.trained_context, n > trained {
                lines.append(.init(Self.tokens(n) + " is above the model's trained context of " + Self.tokens(trained) + ".", tone: .warn))
            }
            if !good && p.answer != "incomplete" {
                lines.append(.init("A start at a fixed size goes ahead whatever the fit says: what does not fit on the card runs on the CPU, more slowly, or pages.",
                                   tone: .muted))
            }
        }
        for issue in p.missing { lines.append(.init(RunnerControl.shown(issue.message), tone: .warn)) }
        if let reason = p.fit?.refusal?.message { lines.append(.init(RunnerControl.shown(reason), tone: .warn)) }
        let needs = p.estimated_bars.filter { !$0.parts.isEmpty }
        if p.answer != "incomplete", !needs.isEmpty {
            let pools = needs.map { need -> String in
                let pool = ["vram": "VRAM", "host_ram": "RAM", "unified": "Unified memory"][need.memory ?? ""] ?? "Memory"
                let parts = need.parts.count > 1 ? " (" + need.parts.map {
                    RunnerControl.shown($0.code.replacingOccurrences(of: "_", with: " ")) + " " + Self.size($0.bytes)
                }.joined(separator: ", ") + ")" : ""
                return pool + " ≈ " + Self.size(need.bytes) + parts
            }
            lines.append(.init("Estimate · " + pools.joined(separator: " · ")))
        }
        var source = "Estimated by Runner"
        if let v = p.runner_version { source += " " + RunnerControl.shown(v) }
        source += "'s fit"
        if let at = Self.clock(p.checked_at) { source += " at " + at }
        source += ", against the memory free then: what running servers hold counts as taken."
        lines.append(.init(source, tone: .muted))
        if let serving = primary?.serving {
            lines.append(.init(RunnerControl.shown(serving) + " keeps its memory until it is stopped.", tone: .muted))
        }
        return lines
    }

    // MARK: buttons

    /// The profile a save would use as it is: one of the model's own whose context is the one chosen.
    func reusableProfile() -> String? {
        guard let m = selectedModel else { return nil }
        return choices?.profiles.first { p in m.profiles.contains(p.profile_id) && p.error == nil && p.context == context }?.profile_id
    }

    /// The name a new profile from the tab gets: the file's name without `.gguf`, in the letters a profile's name may
    /// have, made unique among the saved ones.
    func newProfileName() -> String? {
        guard let m = selectedModel else { return nil }
        let file = m.name ?? URL(fileURLWithPath: m.path).lastPathComponent
        let stem = file.hasSuffix(".gguf") ? String(file.dropLast(5)) : file
        var base = String(stem.unicodeScalars.map { s -> Character in
            s.isASCII && (CharacterSet.alphanumerics.contains(s) || "-_.".unicodeScalars.contains(s)) ? Character(s) : "-"
        })
        while let first = base.first, first == "-" || first == "." { base.removeFirst() }
        if base.isEmpty { base = "model" }
        if context != .auto { base += "-" + context.id }
        base = String(base.prefix(56))
        let taken = Set(choices?.profiles.map(\.profile_id) ?? [])
        if !taken.contains(base) { return base }
        for n in 2...999 where !taken.contains(base + "-" + String(n)) { return base + "-" + String(n) }
        return nil
    }

    func actions() -> [RunnerLocalView.Action] {
        if choices == nil {
            return [.init(id: "list", title: "List models", enabled: !listing)]
        }
        var out: [RunnerLocalView.Action] = [.init(id: "list", title: "List again", enabled: !listing && checkingAll == nil)]
        let busy: Bool = { if case .checking = check { return true }; return checkingAll != nil }()
        let complete = selectedModel?.complete == true
        out.append(.init(id: "check", title: "Check fit", enabled: complete && !busy))
        if let progress = checkingAll {
            out.append(.init(id: "stopChecks", title: "Stop checking (\(progress.done) of \(progress.total))", enabled: true))
        } else {
            out.append(.init(id: "checkAll", title: "Check fits", enabled: !busy && choices?.models.contains { $0.complete } == true))
        }
        let blocked = primary?.elsewhere != nil || primary?.revision == nil
        let checked = saveRefusal() == nil
        out.append(.init(id: "save", title: "Save as Primary", enabled: complete && !blocked && checked && !busy && newOrReused != nil))
        // Start goes with the choice only when that choice is Primary already and its fit was checked as above.
        if let profile = primary?.profile, primary?.serving == nil, primary?.elsewhere == nil, reusableProfile() == profile {
            out.append(.init(id: "start", title: "Start Primary", enabled: checked && !busy))
        }
        return out
    }

    /// Why the checked answer for the choice keeps Save as Primary off, or nil when it lets it go: a fit, or at a
    /// fixed size some layers on the CPU (said in the preview). Paging, a failure to fit and an incomplete estimate
    /// are each said in their own words.
    func saveRefusal() -> String? {
        guard let p = answer else { return "Check fit first: Save as Primary needs Runner's answer for this choice." }
        if p.chosen?.may_page == true {
            return "No preset size fits in memory now, so Save as Primary is off here. A profile that may page can be saved in Advanced controls."
        }
        switch p.answer {
        case "fits", "fits_with_kv", "partial_gpu": return nil
        case "pages": return "Runner says this would page from disk, so Save as Primary is off here. Choose a smaller context or another model."
        case "incomplete": return "Runner's estimate is incomplete, so Save as Primary is off until a check completes."
        default: return "Runner says this does not fit, so Save as Primary is off here. Choose a smaller context or another model."
        }
    }

    private var newOrReused: String? { reusableProfile() ?? newProfileName() }

    func note() -> String? {
        guard choices != nil, selectedModel?.complete == true else { return nil }
        if case .checking = check { return "Choosing a model or a context asks Runner's fit about it and changes nothing." }
        if let elsewhere = primary?.elsewhere {
            return "Save as Primary is off while Primary is " + RunnerControl.shown(elsewhere) + ". Change that in Advanced controls."
        }
        if primary?.revision == nil { return "Save as Primary needs the configured roles, which could not be read." }
        if let refusal = saveRefusal() { return refusal }
        let ctx = context == .auto ? "context Auto" : "context " + context.id
        var text: String
        if let reuse = reusableProfile() {
            text = "Save as Primary makes profile " + RunnerControl.shown(reuse) + " Primary for new panes."
        } else if let name = newProfileName() {
            text = "Save as Primary saves profile " + RunnerControl.shown(name) + " (" + ctx + ", KV and GPU layers Runner's choice, one slot) and makes it Primary for new panes."
        } else {
            return "No free profile name for this model. Save one in Advanced controls."
        }
        text += " Nothing starts"
        if let serving = primary?.serving { text += ", and " + RunnerControl.shown(serving) + " keeps running for its panes" }
        return text + "."
    }
}

/// The Runner tab's card as a shell draws it. Fractions are of each pool's total; a bar that is not `drawn` has no
/// numbers and shows its lines only.
public struct RunnerLocalView: Equatable, Sendable {
    public struct Line: Equatable, Sendable {
        public enum Tone: Equatable, Sendable { case plain, muted, warn }
        public let text: String
        public let tone: Tone
        public init(_ text: String, tone: Tone = .plain) {
            self.text = text
            self.tone = tone
        }
    }

    public struct Bar: Equatable, Sendable {
        public let title: String
        /// Runner's servers' share, measured; nil when not known (then `other` is all that is in use).
        public let runner: Double?
        /// In use by everything else.
        public let other: Double
        /// Runner's estimate for the selection, drawn from where the use ends; may run past the end.
        public let estimate: Double?
        /// Runner's fit says the selection fits.
        public let estimateFits: Bool
        public let drawn: Bool
        public let lines: [Line]
    }

    public struct Option: Equatable, Sendable {
        public let id: String
        public let title: String
    }

    public struct Action: Equatable, Sendable {
        public let id: String
        public let title: String
        public let enabled: Bool
    }

    public let status: Line
    public let bars: [Bar]
    public let readingsNote: Line?
    public let disk: Line?
    public let modelsNote: Line?
    public let models: [Option]
    public let model: String?
    public let contexts: [Option]
    public let context: String
    public let preview: [Line]
    public let actions: [Action]
    public let note: String?
    public let receipt: [String]
}
