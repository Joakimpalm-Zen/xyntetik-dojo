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
            var inkling2_cuda: Bool? = nil
            var qwen4_extended_context: Bool? = nil
        }
        let checked_at: String?
        let runner_version: String?
        var earlier_runner: String? = nil
        let free_disk_bytes: UInt64?
        var total_disk_bytes: UInt64? = nil
        var cache_root: String? = nil
        let models: [Model]
        let profiles: [Profile]
        let errors: [String]
        var catalog: [RunnerCatalogModel]? = nil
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
            struct Refusal: Decodable, Sendable { let code, message: String? }
            let refusal: Refusal?
            struct Model: Decodable, Sendable {
                let architecture: String?
                let sparse: Bool?
                var cudaOptIn = false
                var extendedAbove: Int?
                var trained: Int?
                enum CodingKeys: CodingKey { case architecture, sparse }
            }
            struct Verdict: Decodable, Sendable { let plan: String? }
            struct Machine: Decodable, Sendable { let gpu: String? }
            struct Note: Decodable, Sendable { let code: String? }
            let machine: Machine?
            let notes: [Note]?
            struct Window: Decodable, Sendable { let cap: Int? }
            let context: Window?
            let model: Model?
            struct Plans: Decodable, Sendable {
                struct Device: Decodable, Sendable {
                    struct Placement: Decodable, Sendable { let experts_on_host, backend, mode: String? }
                    let placement: Placement?
                }
                let device: Device?
            }
            let plans: Plans?
            let verdict: Verdict?
            let path: String?
        }
        /// One pool's share of an estimate: the parts Runner's fit counts in it.
        struct Need: Decodable, Sendable {
            struct Part: Decodable, Sendable { let code: String; let bytes: Double }
            let memory: String?
            let device: String?
            let parts: [Part]
            let budget_bytes: Double?
            let short_bytes: Double?
            var pool: String {
                ["vram": "VRAM", "host_ram": "RAM", "unified": "Unified memory"][memory ?? ""] ?? "Memory"
            }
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
        let launch: Launch?
        struct Launch: Decodable, Sendable {
            let binary: String
            let arguments: [String]
            let environment: [String: String]

            // Display only. Never run this text or expose the supervisor's environment.
            var command: String? {
                guard !binary.isEmpty, arguments.first == "--serve" else { return nil }
                let switches = ["RUNNER_INKLING2_CUDA", "RUNNER_QWEN4_CTX_CAP"].compactMap { key -> String? in
                    guard let value = environment[key], UInt32(value) != nil else { return nil }
                    return key + "=" + value
                }
                let words = ([binary] + arguments).map { word -> String in
                    guard word.utf8.count <= 4096 else { return "[argument too long]" }
                    return Shell.quote(RunnerControl.displayText(word))
                }
                return (switches + words).joined(separator: " ")
            }
        }
        /// What was asked about: a saved profile at its revision, or a file (`profile_id` "preview").
        struct Question: Decodable, Sendable {
            let profile_id: String?
            let revision: UInt64?
            let model_path: String?
            let inkling2_cuda: Bool?
            let qwen4_extended_context: Bool?
            let context_mode: String?
            let context: Int?

            func matches(_ requested: Context) -> Bool {
                switch requested {
                case .auto: return context_mode == nil || context_mode == "auto"
                case .tokens(let n):
                    return (context_mode == nil || context_mode == "fixed") && (context == nil || context == n)
                }
            }
        }
        var question: Question? = nil
        var cuda_opt_in: Bool? = nil
        var header_cpu_only: Bool? = nil
        var extended_context: Bool? = nil

        var hostExperts: Bool {
            fit?.verdict?.plan == "device" && fit?.plans?.device?.placement?.experts_on_host?.isEmpty == false
        }

        var shortage: String? {
            let gaps = estimated_bars.compactMap { need -> String? in
                guard let missing = need.short_bytes, missing > 0 else { return nil }
                return RunnerLocal.size(missing) + " more " + need.pool
            }
            guard !gaps.isEmpty else { return nil }
            let at = context.map { " at " + RunnerLocal.tokens($0) } ?? ""
            return "Needs " + gaps.joined(separator: " and ") + at
        }

        var budgetLines: [RunnerLocalView.Line] {
            estimated_bars.compactMap { need in
                guard let budget = need.budget_bytes, budget > 0, !need.parts.isEmpty else { return nil }
                return .init(need.pool + " budget at check · " + RunnerLocal.size(budget) + " · estimated use " + RunnerLocal.size(need.bytes))
            }
        }

        // Older Metal fits size unified RAM under host even when the GPU
        // participates. Only name a backend when Runner identified one.
        var cpuOnly: Bool {
            guard header_cpu_only != true, fit?.verdict?.plan == "host" else { return false }
            return fit?.machine?.gpu == nil || fit?.plans?.device?.placement?.mode == "cpu"
                || fit?.notes?.contains(where: { $0.code == "runs_on_cpu" }) == true
        }

        var execution: String? {
            if header_cpu_only == true { return "CPU estimate · check GPU after download" }
            if fit?.verdict?.plan == "host" { return cpuOnly ? "CPU only" : "GPU placement unknown" }
            guard fit?.verdict?.plan == "device" else { return nil }
            let device = fit?.plans?.device?.placement
            let mixed = device?.mode == "mixed" || device?.mode == "partial" || hostExperts || answer == "partial_gpu"
            if device?.backend == "metal" { return mixed ? "Metal + CPU" : "Metal" }
            if device?.backend == "cuda", device?.mode == "mixed" { return "CUDA + CPU" }
            return nil
        }

        var placement: String {
            if let execution { return execution }
            if hostExperts { return "GPU + RAM" }
            if answer == "partial_gpu" { return "GPU + CPU · slower" }
            if let gpu_layers, gpu_layers > 0, gpu_layers == layers { return "Fits on GPU" }
            return "Fits"
        }

        var metadata: Fit.Model? {
            guard var model = fit?.model else { return nil }
            model.cudaOptIn = cuda_opt_in == true
            model.trained = trained_context
            if extended_context == true { model.extendedAbove = fit?.context?.cap }
            return model
        }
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
        /// That server's state: `serving` (its model loaded), `loading`, or `unloaded` (it loads on the next request).
        var state = "serving"
        var localFile: String? = nil

        var loaded: Bool { serving != nil && state == "serving" }
        var loading: Bool { serving != nil && ["loading", "starting"].contains(state) }
    }

    /// What Load local models brought: the raw `model.choices` answer, and Primary from the status beside it.
    struct Listed: Sendable, Equatable {
        let choices: Data
        let primary: Primary
    }

    static func decodeChoices(_ data: Data) -> Choices? { try? JSONDecoder().decode(Choices.self, from: data) }

    static func decodePreview(_ data: Data) -> Preview? {
        let decoder = JSONDecoder()
        if let preview = try? decoder.decode(Preview.self, from: data) { return preview }
        // A Hub check can stop before it asks Runner about any context sizes.
        guard var reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              reply["answer"] as? String == "incomplete", reply["steps"] == nil else { return nil }
        reply["steps"] = []
        guard let normalized = try? JSONSerialization.data(withJSONObject: reply) else { return nil }
        return try? decoder.decode(Preview.self, from: normalized)
    }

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

    var metadata: [String: Preview.Fit.Model] = [:]
    // Runner Control identifies opt-in models. Normal CUDA placement is automatic.
    var cudaEnabled = false
    var retryDownload: RunnerDownload?
    var installer: RunnerRoles.Control?
    func hasCUDAOption(_ path: String) -> Bool { metadata[path]?.cudaOptIn == true }
    func usesCUDA(_ path: String) -> Bool { cudaChoice == true && hasCUDAOption(path) }

    // Only the explicitly labelled manual choice authorizes an extended window.
    // Carrying a number across models must never carry this setting with it.
    var extended: Asked?
    func extendedChoice(path: String, context: Context) -> Bool {
        guard case .tokens(let n) = context, let info = metadata[path],
              let cap = info.extendedAbove, let trained = info.trained else { return false }
        return n > cap && n <= trained
    }

    mutating func selectContext(_ selected: Context) {
        context = selected
        extended = model.flatMap { extendedChoice(path: $0, context: selected) ? Asked(path: $0, context: selected) : nil }
        receipt = []
    }

    mutating func remember(_ preview: Preview, for path: String) {
        guard var info = preview.metadata else { return }
        if preview.question?.qwen4_extended_context == true {
            // An extended probe reports the requested cap, not the normal one.
            info.extendedAbove = metadata[path]?.extendedAbove
        }
        metadata[path] = info
    }

    var cudaChoice: Bool? {
        #if os(Linux)
        cudaEnabled
        #else
        nil
        #endif
    }

    mutating func setCUDA(_ enabled: Bool) {
        guard cudaEnabled != enabled else { return }
        cudaEnabled = enabled
        browser.invalidate()
        verdicts = verdicts.filter { !hasCUDAOption($0.key) }
        if let model, hasCUDAOption(model) {
            check = .none
            receipt = []
        }
    }

    /// Both individual and batch checks must describe the file that the owner
    /// selected. A profile can be edited between listing and previewing it.
    mutating func receive(_ reply: Checked<Data>, for asked: Asked) {
        let current = asked.path == model && asked.context == context
        let why: String
        switch reply {
        case .failure(let message): why = message
        case .success(let data):
            if let preview = Self.decodePreview(data) {
                let paths = [preview.question?.model_path, preview.fit?.path].compactMap { $0 }
                let deviceMatches = preview.question?.inkling2_cuda.map { $0 == usesCUDA(asked.path) } ?? true
                let windowMatches = (preview.question?.qwen4_extended_context ?? false) == (extended == asked)
                let sameFile = paths.allSatisfy { path in
                    path == asked.path || (path.hasPrefix("/") && asked.path.hasPrefix("/") &&
                        URL(fileURLWithPath: path).resolvingSymlinksInPath().path ==
                        URL(fileURLWithPath: asked.path).resolvingSymlinksInPath().path)
                }
                if sameFile && deviceMatches && windowMatches && preview.question?.matches(asked.context) != false {
                    remember(preview, for: asked.path)
                    if asked.context == .auto { verdicts[asked.path] = preview }
                    if current { check = .answer(asked, preview) }
                    return
                }
                why = "The file, context or CUDA setting changed. Refresh local models before rechecking."
            } else {
                why = "Invalid fit report"
            }
        }
        if asked.context == .auto { verdicts[asked.path] = nil }
        if current { check = .failed(asked, why) }
    }

    mutating func beginAnalysis() {
        verdicts.removeAll()
        if context == .auto { check = .none }
        if case .checking = check { check = .none }
    }

    func savedProfile(path: String, context: Context) -> Choices.Profile? {
        guard let m = choices?.models.first(where: { $0.path == path }) else { return nil }
        let matches = choices?.profiles.filter { m.profiles.contains($0.profile_id) && $0.error == nil && $0.context == context
            && ($0.inkling2_cuda ?? false) == usesCUDA(path)
            && ($0.qwen4_extended_context ?? false) == (extended == Asked(path: path, context: context)) } ?? []
        return matches.first { $0.profile_id == primary?.profile } ?? matches.first
    }

    func question(path: String, context: Context) -> [String: Any] {
        if let saved = savedProfile(path: path, context: context) { return ["profile_id": saved.profile_id] }
        var request: [String: Any] = ["path": path]
        switch context {
        case .auto: request["context"] = "auto"
        case .tokens(let n): request["context"] = n
        }
        if cudaChoice == true && (metadata[path] == nil || hasCUDAOption(path)) { request["cuda_opt_in"] = true }
        if extended == Asked(path: path, context: context) { request["qwen4_extended_context"] = true }
        return request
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

        var machine: RunnerReadings.Machine? {
            switch self {
            case .live(let live): return live.machine
            case .once(let reading): return reading
            default: return nil
            }
        }
    }

    /// The preview of one choice: the model's path and the context it was asked at.
    struct Asked: Equatable, Sendable {
        let path: String
        let context: Context
    }

    enum Check: Sendable {
        case none
        case released(Asked)
        case checking(Asked)
        case answer(Asked, Preview)
        case failed(Asked, String)
    }

    // MARK: the card's state, as `RunnerTab` keeps it

    /// The look found a supervisor running: true, none: false, not known: nil.
    var controllerRunning: Bool?
    var readings: Readings = .none
    var choices: Choices?
    var browser = RunnerBrowser()
    var pulls: [RunnerOperation] = []
    var submitting = Set<String>()
    var indexing = Set<String>()
    var downloadNotice: String?
    var listing = false
    var listProblem: String?
    private var listedPrimary: Primary?
    /// The catalogue is a snapshot. A pause or stop can arrive on the watch long after it was read.
    var primary: Primary? {
        get {
            guard var current = listedPrimary, let code = primaryServer()?.condition.code else { return listedPrimary }
            switch code {
            case "ok", "idle", "working", "memory_low", "waiting_for_slot", "rebuilding_prefix", "slow_decode": current.state = "serving"
            case "paused", "stopped", "unloaded", "loading", "failed", "draining", "not_answering": current.state = code
            default: break
            }
            return current
        }
        set { listedPrimary = newValue }
    }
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

    /// Auto checks the presets. The manual list also offers the exact trained limit.
    static let presets = [262_144, 131_072, 65_536, 32_768, 16_384, 8_192, 4_096]

    static func sizes(trained: Int?) -> [Int] {
        var sizes = presets.filter { s in trained.map { s <= $0 } ?? true }
        if let t = trained, t > 0, t <= Int(Int32.max), !presets.contains(t) { sizes.append(t) }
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
            receipt: receipt.map(RunnerControl.shown),
            studio: studio(at: now, controls: controls)
        )
    }

    func status() -> RunnerLocalView.Line {
        if let primary {
            if let elsewhere = primary.elsewhere { return .init("Primary · " + RunnerControl.shown(elsewhere)) }
            if let profile = primary.profile {
                let name = RunnerControl.shown(profile)
                if let serving = primary.serving, !primary.loaded {
                    return .init("Primary · " + name + " · " + RunnerControl.shown(serving) + " " + RunnerControl.shown(primary.state))
                }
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

    /// Negative fit estimates can outlive the server that was taking up memory.
    /// Forget them on release without starting new probes from the passive watch.
    private var holdingMemory = Set<String>()

    mutating func observe(_ snapshot: RunnerReadings) {
        let active = Set(snapshot.telemetry.compactMap { server -> String? in
            guard server.endpoint_id == nil, !Self.holdsNothing(server), server.condition.code != "unloaded" else { return nil }
            return server.instance_id
        })
        defer {
            holdingMemory = active
            readings = .live(snapshot)
        }
        guard !holdingMemory.isSubset(of: active) else { return }
        func limited(_ p: Preview) -> Bool {
            p.chosen?.may_page == true || p.answer == "pages" || p.answer == "partial_gpu"
        }
        verdicts = verdicts.filter { !limited($0.value) }
        if case .answer(let asked, let preview) = check, limited(preview) {
            check = .released(asked)
        }
    }

    static func holdsNothing(_ server: RunnerReadings.Server) -> Bool {
        ["paused", "stopped", "failed"].contains(server.condition.code ?? "")
    }

    /// The estimate for one pool of the current answer.
    private func needs(_ memory: String, device: String?, single: Bool) -> [Preview.Need] {
        guard let preview = browser.discover ? onlineEstimate : answer, preview.answer != "incomplete" else { return [] }
        return preview.estimated_bars.filter { need in
            guard need.memory == memory, !need.parts.isEmpty else { return false }
            if memory == "vram", !single, let device, let named = need.device { return named == device }
            return true
        }
    }

    private static func reading(_ m: RunnerReadings.Measure) -> Double? {
        guard m.unit == "bytes", ["measured", "stale"].contains(m.state), let v = m.value, v >= 0, v.isFinite else { return nil }
        return v
    }

    // macOS estimates available unified memory from free and inactive pages.
    // Keep totals, discrete GPU readings and per-process usage on their existing rules.
    private func availableRAM(_ machine: RunnerReadings.Machine) -> Double? {
        let available = machine.ram_available_bytes
        return available.state == "stale" ? Self.reading(available) : available.bytes(allowEstimate: unified)
    }

    private var availabilityIsEstimated: Bool {
        unified && readings.machine?.ram_available_bytes.state == "estimated"
    }

    func bars(at now: Date) -> [RunnerLocalView.Bar] {
        guard let machine = readings.machine else { return [] }
        let servers: [RunnerReadings.Server]?
        if case .live(let live) = readings { servers = live.telemetry } else { servers = nil }
        let preview = browser.discover ? onlineEstimate : answer
        func bar(_ title: String, total: RunnerReadings.Measure, used: Double?, free: Double?, usedText: String,
                 memory: String, device: String?, single: Bool) -> RunnerLocalView.Bar {
            guard let size = Self.reading(total), size > 0, let used, let free else {
                let why = total.text(at: now)
                return .init(title: title, runner: nil, other: 0, estimate: nil, estimateFits: true, drawn: false,
                             lines: [.init(why.hasPrefix("Not available") ? why : "Not available", tone: .muted)])
            }
            var lines: [RunnerLocalView.Line] = []
            let stale = total.state == "stale" ? " · " + total.text(at: now) : ""
            let available = " · available " + Self.size(free) + (availabilityIsEstimated ? " (estimated)" : "")
                + " of " + Self.size(size) + stale
            var runner: Double?
            if let servers {
                let (held, why) = runnerShare(servers, memory: memory, device: device, single: single)
                if let held {
                    runner = min(held, used)
                    let who = servers.isEmpty ? "Runner none running" : "Runner " + Self.size(held)
                    lines.append(.init(who + " · other " + Self.size(max(0, used - (runner ?? 0))) + available))
                } else {
                    lines.append(.init("In use " + Self.size(used) + available))
                    lines.append(.init("Runner's share not available (" + (why ?? "not measured") + ")", tone: .muted))
                }
            } else {
                lines.append(.init("In use " + Self.size(used) + available))
                lines.append(.init("Runner's share not known: no supervisor runs to say what its servers hold", tone: .muted))
            }
            var estimate: Double?
            let pool = needs(memory, device: device, single: single)
            let fits = preview.map { p in
                if p.estimated_bars.contains(where: { ($0.short_bytes ?? 0) > 0 }) { return !pool.contains { ($0.short_bytes ?? 0) > 0 } }
                return ["fits", "fits_with_kv", "partial_gpu"].contains(p.answer)
            } ?? true
            if !pool.isEmpty {
                let needed = pool.reduce(0) { $0 + $1.bytes }
                estimate = needed / size
                lines.append(.init("Selected model ≈ " + Self.size(needed) + " (Runner's estimate against memory free when it was asked)",
                                   tone: fits ? .plain : .warn))
            }
            let usedPart = used / size
            return .init(title: title, runner: runner.map { $0 / size }, other: usedPart - (runner ?? 0) / size,
                         estimate: estimate, estimateFits: fits, drawn: true, lines: lines)
        }
        let ramTotal = machine.ram_total_bytes
        let ramFree = availableRAM(machine)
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
            return .init("Models are listed when you press Load local models. That connects to the local controller, starting it "
                         + "if it is not running. No model is loaded.", tone: .muted)
        }
        var lines: [String] = []
        if choices.models.isEmpty && choices.earlier_runner == nil { lines.append("No local models found. Link an existing GGUF or choose Discover.") }
        if choices.runner_version == nil && choices.earlier_runner == nil { lines.append("Install Runner checks the latest release online before you confirm.") }
        lines += choices.errors.map(RunnerControl.shown)
        if let at = Self.clock(choices.checked_at) { lines.append("Listed at " + at + ". Downloaded means the files are complete; it says nothing of fit.") }
        return lines.isEmpty ? nil : .init(lines.joined(separator: " "), tone: choices.errors.isEmpty ? .muted : .warn)
    }

    /// Fits checked first, then not checked, then those that would page or not fit, then those with files missing.
    static let unconfirmedSplit = "Auto could not confirm the GPU and CPU split. Check a fixed size."

    private func rank(_ m: Choices.Model) -> Int {
        if !m.complete { return 3 }
        guard let p = atAuto(m.path) else { return 1 }
        if p.chosen?.may_page == false, p.shortage == nil, ["fits", "fits_with_kv", "partial_gpu"].contains(p.answer) { return 0 }
        return p.answer == "incomplete" ? 1 : 2
    }

    func modelWords(_ m: Choices.Model) -> String {
        if !m.complete { return "files missing" }
        guard let p = atAuto(m.path) else { return "fit not checked" }
        if p.answer == "incomplete" { return "fit incomplete" }
        if let why = p.shortage { return why }
        guard let chosen = p.chosen else { return Self.verdict(p.answer).lowercased() }
        if p.answer == "partial_gpu" && chosen.may_page { return "needs CPU and GPU · choose a fixed size" }
        if chosen.may_page { return "no preset size fits now" }
        return "fits, Auto " + String(chosen.tokens)
    }

    func modelOptions() -> [RunnerLocalView.Option] {
        guard let choices else { return [] }
        let sorted = choices.models.enumerated().filter { _, m in
            m.path == model || browser.family == "All" || family(m) == browser.family
        }.sorted { a, b in
            let (ra, rb) = (rank(a.element), rank(b.element))
            if browser.order == "Fit first" { return ra != rb ? ra < rb : a.offset < b.offset }
            return browser.earlier((Self.name(a.element), a.element.bytes, ra), (Self.name(b.element), b.element.bytes, rb))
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
        let info = model.flatMap { metadata[$0] }
        let trained = (answer ?? known)?.trained_context ?? info?.trained
        var auto = "Auto · largest fitting size"
        if let chosen = known?.chosen {
            if known?.answer == "partial_gpu" { auto += chosen.may_page ? " (no full GPU fit)" : " (GPU + CPU · " + String(chosen.tokens) + ")" }
            else { auto += chosen.may_page ? " (none fits now: " + String(chosen.tokens) + ", may page)" : " (now " + String(chosen.tokens) + ")" }
        }
        var options = [RunnerLocalView.Option(id: "auto", title: auto)]
        var sizes = Self.sizes(trained: trained)
        if let cap = info?.extendedAbove, !sizes.contains(cap) { sizes.append(cap); sizes.sort(by: >) }
        if case .tokens(let n) = context, !sizes.contains(n) { sizes.append(n); sizes.sort(by: >) }
        for n in sizes {
            var title = String(n)
            if let model, extendedChoice(path: model, context: .tokens(n)) {
                title += " · extended (experimental)"
            } else if n == info?.extendedAbove {
                title += " · Runner default limit"
            } else if let step = known?.steps.first(where: { $0.context == n }) {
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
            return [.init("Fit not checked for this choice. Choose a model or context, or press Recheck selected model.", tone: .muted)]
        }
        var lines: [RunnerLocalView.Line] = []
        let good = ["fits", "fits_with_kv"].contains(p.answer)
        var head = [Self.verdict(p.answer)]
        if let n = p.context { head.append(Self.tokens(n)) }
        if let kv = p.kv_format { head.append("KV " + RunnerControl.shown(kv)) }
        if let execution = p.execution { head.append(execution) }
        if let on = p.gpu_layers, let all = p.layers { head.append("\(on) of \(all) layers on the GPU") }
        lines.append(.init("Runner's fit · " + head.joined(separator: " · "), tone: good ? .plain : .warn))
        if context == .auto, let chosen = p.chosen {
            if p.answer == "partial_gpu" {
                let message = chosen.may_page ? Self.unconfirmedSplit
                    : "Auto uses CPU and GPU together at " + Self.tokens(chosen.tokens) + ". Some layers run on the CPU."
                lines.append(.init(message, tone: .warn))
            } else if chosen.may_page {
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
                let parts = need.parts.count > 1 ? " (" + need.parts.map {
                    RunnerControl.shown($0.code.replacingOccurrences(of: "_", with: " ")) + " " + Self.size($0.bytes)
                }.joined(separator: ", ") + ")" : ""
                return need.pool + " ≈ " + Self.size(need.bytes) + parts
            }
            lines.append(.init("Estimate · " + pools.joined(separator: " · ")))
        }
        lines += p.budgetLines
        var source = "Estimated by Runner"
        if let v = p.runner_version { source += " " + RunnerControl.shown(v) }
        source += "'s fit"
        if let at = Self.clock(p.checked_at) { source += " at " + at }
        source += ", against the memory free then: what running servers hold counts as taken."
        lines.append(.init(source, tone: .muted))
        if let serving = primary?.serving, primary?.loaded == true || primary?.loading == true {
            lines.append(.init(RunnerControl.shown(serving) + " keeps its memory until it is stopped.", tone: .muted))
        }
        return lines
    }

    // MARK: the Studio grouping

    typealias Studio = RunnerLocalView.Studio

    /// GiB with one decimal, the figure of a meter or a tile.
    static func gib(_ bytes: Double) -> String { String(format: "%.1f", bytes / 1_073_741_824) }

    /// A pool's size in whole GiB, or with one decimal below ten.
    static func whole(_ bytes: Double) -> String {
        let g = bytes / 1_073_741_824
        return (g >= 10 ? String(format: "%.0f", g) : String(format: "%.1f", g)) + " GiB"
    }

    static func name(_ m: Choices.Model) -> String {
        let file = RunnerControl.shown(m.name ?? URL(fileURLWithPath: m.path).lastPathComponent)
        return file.hasSuffix(".gguf") ? String(file.dropLast(5)) : file
    }

    /// The server running Primary's profile, as the readings have it.
    private func primaryServer() -> RunnerReadings.Server? {
        guard let name = listedPrimary?.serving, case .live(let r) = readings else { return nil }
        return r.telemetry.first { $0.name == name }
    }

    var transportNote: String?
    var transportBusy = false

    // Only the watch supplies live, managed instance IDs. Never act on the model
    // highlighted in the browser or on an attached endpoint.
    var transportServer: RunnerReadings.Server? {
        guard case .live(let snapshot) = readings else { return nil }
        let managed = snapshot.telemetry.filter { $0.instance_id?.isEmpty == false && $0.endpoint_id == nil }
        let active = managed.filter { !Self.holdsNothing($0) }
        let candidates = active.isEmpty ? managed.filter { $0.condition.code == "paused" } : active
        return candidates.first { $0.name == primary?.serving } ?? candidates.first
    }

    var playback: [RunnerLocalView.Action] {
        let server = transportServer
        let code = server?.condition.code
        let available = !transportBusy && !listing
        let paused = code == "paused"
        let primaryReady = primary?.profile != nil || primary?.localFile != nil
        let canStart = server == nil && primaryReady && primary?.loaded != true && primary?.loading != true
        let canPause = server != nil && !paused && !["draining", "loading", "starting", "not_answering"].contains(code ?? "")
        return [
            .init(id: "play", title: "Play", enabled: available && (paused || canStart || (code == "unloaded" && server?.name == primary?.serving))),
            .init(id: "pause", title: "Pause", enabled: available && canPause),
        ]
    }

    func studioHeader() -> Studio.Header {
        var result = primaryHeader()
        if let server = transportServer, server.name != primary?.serving {
            let code = server.condition.code ?? "unknown"
            let state: String
            switch code {
            case "ok", "idle", "working", "memory_low", "waiting_for_slot", "rebuilding_prefix", "slow_decode": state = "Running"
            default: state = RunnerControl.shown(code.replacingOccurrences(of: "_", with: " ").capitalized)
            }
            result = .init(title: "Runner · " + RunnerControl.shown(server.name), state: state,
                           mood: state == "Running" ? .good : state == "Paused" ? .muted : .plain,
                           detail: state == "Paused" ? "The model has released its memory. Play resumes this server."
                                                     : RunnerControl.shown(server.condition.message))
        }
        if case .failed = readings, controllerRunning == true {
            result = .init(title: "Runner", state: "Status unavailable", mood: .warn, detail: "Refresh to reconnect.")
        }
        if let server = transportServer, !Self.holdsNothing(server), server.condition.code != "unloaded" {
            var notes = [result.detail]
            if let tokens = server.loaded_context { notes.append(String(tokens) + " tokens loaded") }
            if let layers = server.loaded_gpu_layers { notes.append(layers == 0 ? "CPU only" : String(layers) + " layers on GPU") }
            result = .init(title: result.title, state: result.state, mood: result.mood, detail: notes.joined(separator: " · "))
        }
        if let transportNote { result = .init(title: result.title, state: result.state, mood: result.mood, detail: transportNote) }
        return result
    }

    private func primaryHeader() -> Studio.Header {
        if let primary {
            let title, source: String
            if let file = primary.localFile {
                title = RunnerControl.shown(URL(fileURLWithPath: file).deletingPathExtension().lastPathComponent)
                source = "Local override"
            } else if let elsewhere = primary.elsewhere {
                return .init(title: "Primary", state: nil, mood: .plain, detail: "Primary is " + RunnerControl.shown(elsewhere))
            } else if let profile = primary.profile {
                let path = choices?.profiles.first { $0.profile_id == profile }?.path
                title = path.flatMap { p in choices?.models.first { $0.path == p } }.map(Self.name) ?? RunnerControl.shown(profile)
                source = "Profile " + RunnerControl.shown(profile)
            } else {
                return .init(title: "Primary is not set", state: "Stopped", mood: .muted,
                             detail: "Choose a model below and save it as Primary.")
            }
            guard let serving = primary.serving else {
                return .init(title: title, state: "Not running", mood: .muted, detail: source + " · Primary")
            }
            var detail = [source, "server " + RunnerControl.shown(serving)]
            let state: String, mood: Studio.Mood
            switch primary.state {
            case "serving": state = "Running"; mood = .good
            case "loading", "starting": state = "Loading"; mood = .plain
            case "unloaded": state = "Unloaded"; mood = .muted; detail.append("its model loads on the next request")
            case "failed", "not_answering": state = primary.state == "failed" ? "Failed" : "Not answering"; mood = .warn
            default: state = RunnerControl.shown(primary.state.capitalized); mood = .muted
            }
            if let server = primaryServer() {
                if let busy = server.slots.busy.value, server.slots.busy.state == "measured" {
                    detail.append(String(format: "%.0f", busy) + (busy == 1 ? " active request" : " active requests"))
                }
            }
            return .init(title: title, state: state, mood: mood, detail: detail.joined(separator: " · "))
        }
        let servers: [String]
        if case .live(let r) = readings {
            servers = r.telemetry.map { s in
                RunnerControl.shown(s.name) + (Self.holdsNothing(s) ? " " + (s.condition.code ?? "") : " " + RunnerControl.shown(s.condition.message).lowercased())
            }
        } else { servers = [] }
        switch controllerRunning {
        case true?:
            return .init(title: "Runner on this computer", state: servers.isEmpty ? "No active model" : "Checking", mood: .muted,
                         detail: servers.isEmpty ? "Load local models to see Primary and the models here." : "Servers · " + servers.joined(separator: " · "))
        case false?:
            return .init(title: "Runner on this computer", state: "Controller not running", mood: .muted,
                         detail: "Nothing is managed. Load local models starts the controller without loading a model.")
        case nil:
            return .init(title: "Runner on this computer", state: nil, mood: .muted, detail: "Not checked yet.")
        }
    }

    func studioMeters(at now: Date) -> [Studio.Meter] {
        var meters = bars(at: now).map { bar -> Studio.Meter in
            // The figures come from the lines' own reading: recomputed here from the same machine values.
            studioMeter(bar, at: now)
        }
        meters.append(diskMeter())
        return meters
    }

    private func studioMeter(_ bar: RunnerLocalView.Bar, at now: Date) -> Studio.Meter {
        guard bar.drawn, let numbers = poolNumbers(bar.title, at: now) else {
            return .init(title: bar.title, total: nil, figure: nil, unit: "GiB free", segments: [], estimate: nil, estimateFits: true,
                         legend: [], notes: bar.lines)
        }
        var segments: [Studio.Meter.Segment] = []
        var legend: [Studio.Meter.Legend] = []
        var notes: [RunnerLocalView.Line] = []
        if let runner = bar.runner {
            segments.append(.init(part: .runner, fraction: runner))
            segments.append(.init(part: .other, fraction: bar.other))
            legend.append(.init(part: .runner, text: "Runner " + Self.gib(runner * numbers.total)))
            legend.append(.init(part: .other, text: "Other " + Self.gib(bar.other * numbers.total)))
        } else {
            segments.append(.init(part: .used, fraction: bar.other))
            legend.append(.init(part: .used, text: "In use " + Self.gib(bar.other * numbers.total)))
            if let why = bar.lines.first(where: { $0.text.hasPrefix("Runner's share") }) { notes.append(why) }
        }
        if numbers.stale { notes.append(.init("Reading stale" + numbers.age, tone: .warn)) }
        if let estimate = bar.lines.first(where: { $0.text.hasPrefix("Selected model") }) { notes.append(estimate) }
        let unit = availabilityIsEstimated ? "GiB available (estimated)" : "GiB free"
        return .init(title: bar.title, total: Self.whole(numbers.total), figure: Self.gib(numbers.free), unit: unit,
                     segments: segments, estimate: bar.estimate, estimateFits: bar.estimateFits, legend: legend, notes: notes)
    }

    /// The total and free bytes behind one drawn bar, read again from the machine reading it came from.
    private func poolNumbers(_ title: String, at now: Date) -> (total: Double, free: Double, stale: Bool, age: String)? {
        guard let machine = readings.machine else { return nil }
        func age(_ m: RunnerReadings.Measure) -> String {
            let text = m.text(at: now)
            guard let open = text.range(of: "(stale") else { return "" }
            return String(text[open.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: " )"))
        }
        if title == "RAM" || title == "Unified memory" {
            guard let total = Self.reading(machine.ram_total_bytes), let free = availableRAM(machine) else { return nil }
            return (total, min(free, total), machine.ram_total_bytes.state == "stale", age(machine.ram_total_bytes))
        }
        for gpu in machine.gpus where "VRAM" + (gpu.name.map { " · " + RunnerControl.shown($0) } ?? "") == title {
            guard let t = gpu.vram_total_bytes, let total = Self.reading(t), let u = gpu.vram_used_bytes, let used = Self.reading(u) else { return nil }
            return (total, max(0, total - min(used, total)), t.state == "stale", age(t))
        }
        return nil
    }

    func diskMeter() -> Studio.Meter {
        let title = "Disk"
        guard let choices, let free = choices.free_disk_bytes.map({ Double($0) }) else {
            let why = choices == nil ? "Read with the models: press Load local models." : "Runner's download cache could not be read."
            return .init(title: title, total: nil, figure: nil, unit: "GiB free", segments: [], estimate: nil, estimateFits: true,
                         legend: [], notes: [.init(why, tone: .muted)])
        }
        var notes: [RunnerLocalView.Line] = [.init("The disk that holds Runner's download cache", tone: .muted)]
        let additional = browser.discover ? onlineResult?.downloadBytes.map { Double($0) } : nil
        if let additional {
            notes.append(.init(Self.size(additional) + " to download · model files on disk", tone: additional <= free ? .muted : .warn))
        }
        if !browser.discover, let m = selectedModel, m.complete { notes.append(.init("Selected model already on disk · nothing to download", tone: .muted)) }
        guard let total = choices.total_disk_bytes.map({ Double($0) }), total > 0 else {
            return .init(title: title, total: nil, figure: Self.gib(free), unit: "GiB free", segments: [], estimate: nil, estimateFits: true,
                         legend: [], notes: notes)
        }
        let used = max(0, total - min(free, total))
        return .init(title: title, total: Self.whole(total), figure: Self.gib(free), unit: "GiB free",
                     segments: [.init(part: .used, fraction: used / total)], estimate: additional.map { $0 / total },
                     estimateFits: additional.map { $0 <= free } ?? true,
                     legend: [.init(part: .used, text: "Used " + Self.gib(used))], notes: notes)
    }

    func studioSetup(controls: Bool) -> Studio.Setup {
        let online = browser.discover
        let m = online ? nil : selectedModel
        let p = online ? onlineEstimate : answer
        var modelHint = "Load local models to choose", modelMood = Studio.Mood.muted
        if let m {
            if !m.complete { modelHint = "Files missing"; modelMood = .warn }
            else if p?.answer == "partial_gpu" {
                modelHint = "Needs CPU and GPU"; modelMood = .warn
            } else if context != .auto, let p, ["fits", "fits_with_kv"].contains(p.answer) {
                modelHint = "Fits at this size"; modelMood = .good
            } else if let verdict = atAuto(m.path), verdict.answer != "incomplete" {
                if verdict.answer == "partial_gpu" {
                    modelHint = "Needs CPU and GPU"; modelMood = .warn
                } else if verdict.chosen?.may_page == false, ["fits", "fits_with_kv"].contains(verdict.answer) {
                    modelHint = "Fits this machine"; modelMood = .good
                } else { modelHint = "No preset size fits now"; modelMood = .warn }
            } else { modelHint = "Fit not checked" }
        }
        let auto = (online ? browser.context : context) == .auto
        var explanation = auto
            ? "Auto checks presets up to 262144 tokens and chooses the largest fit at each start."
            : "A fixed size starts as asked, whatever the fit says."
        var settings: [String] = []
        if let execution = p?.execution { settings.append(execution) }
        if p?.hostExperts == true { settings.append("Some experts stay in RAM") }
        else if let layers = p?.gpu_layers, let total = p?.layers { settings.append("GPU layers \(layers)/\(total)") }
        if let kv = p?.kv_format { settings.append("KV " + RunnerControl.shown(kv)) }
        if !online, let profile = reusableProfile() { settings.append("Saved profile " + RunnerControl.shown(profile)) }
        if !settings.isEmpty { explanation += " " + settings.joined(separator: " · ") }
        let shared = unified || p?.estimated_bars.contains { $0.memory == "unified" } == true
        let ram = p.flatMap { needIn(p: $0, shared ? "unified" : "host_ram") }
        let vram = p.flatMap { needIn(p: $0, "vram") }
        var tiles = [Studio.Tile(title: shared ? "Unified" : "RAM", figure: ram.map(Self.gib) ?? "–")]
        if !shared { tiles.append(.init(title: "VRAM", figure: vram.map(Self.gib) ?? (p?.cpuOnly == true ? "CPU only" : "–"))) }
        let fileBytes = online ? onlineItem?.bytes : m?.bytes
        tiles.append(.init(title: "Disk", figure: fileBytes.map { Self.gib(Double($0)) } ?? "–"))
        var tilesNote = "GiB · check fit for Runner's estimate"
        if p != nil { tilesNote = "GiB · Runner's estimate" + (Self.clock(p?.checked_at).map { " at " + $0 } ?? "") }
        if online {
            let result = onlineResult
            let ready = result?.download != nil
            let enabled = controls && browser.progress == nil && !listing
            let check = RunnerLocalView.Action(id: "checkOnline", title: ready ? "Recheck online" : "Check fit online", enabled: enabled)
            let action = ready ? RunnerLocalView.Action(id: "download", title: "Download · " + Self.gib(Double(result?.downloadBytes ?? onlineItem?.bytes ?? 0)) + " GiB", enabled: enabled) : check
            var details = p?.steps.map { RunnerLocalView.Line(String($0.context ?? 0) + " · " + Self.stepWord($0.answer)) } ?? []
            details += p?.budgetLines ?? []
            if let verified = result?.download {
                details.append(.init("Revision " + verified.revision))
                details += verified.files.map { .init(RunnerControl.shown($0)) }
            }
            return .init(cuda: cudaChoice, modelHint: onlineItem?.family ?? "", modelMood: .muted,
                         contextHint: auto ? "Largest fit" : "Fixed size", explanation: explanation,
                         tiles: tiles, tilesNote: tilesNote, status: p?.shortage ?? result?.detail ?? (onlineItem == nil ? "Select a model in Discover" : "Unchecked"),
                         statusMood: ready ? .good : (result?.rejected == true ? .warn : .muted),
                         warnings: browser.extended ? [.init("Experimental context. A memory fit does not verify answer quality.", tone: .warn)] : [],
                         details: details, primary: onlineItem == nil ? nil : action, more: ready ? [check] : [])
        }
        let (status, mood) = studioStatus(p)
        // The first line of an answer is the status's, said again: the rest is warnings, shown, or details, folded.
        let lines = Array(previewLines().dropFirst(p == nil ? 0 : 1))
        var warnings = lines.filter { $0.tone == .warn }
        if let model, extended == Asked(path: model, context: context) {
            warnings.append(.init("Experimental extended context. A memory fit does not verify answer quality at this length.", tone: .warn))
        } else if let model, let cap = metadata[model]?.extendedAbove {
            warnings.append(.init("Runner limits Auto to " + Self.tokens(cap) + ". Choose an experimental size under Context to check a longer window.", tone: .muted))
        }
        if let model, usesCUDA(model), vram != nil, ram == nil {
            warnings.append(.init("Runner reports VRAM only for this CUDA plan. Host RAM use is unknown.", tone: .muted))
        }
        if choices?.models.isEmpty == false, let note = modelsNote(), note.tone == .warn { warnings.append(note) }
        let details = p == nil ? [] : previewLines().filter { $0.tone != .warn || $0 == previewLines().first }
        let all = controls ? actions() : []
        let save = all.first { $0.id == "save" }
        let start = all.first { $0.id == "start" }
        var primaryAction: RunnerLocalView.Action? = start ?? save
        let run = all.first { $0.id == "run" }
        if let run {
            primaryAction = run
            explanation += " Start keeps your default and existing panes unchanged."
        }
        // The choice is what Primary serves now, or is loading: nothing to save or start.
        if choiceIsPrimary, primary?.loaded == true { primaryAction = controls ? .init(id: "loaded", title: "Loaded", enabled: false) : nil }
        if choiceIsPrimary, primary?.loading == true { primaryAction = controls ? .init(id: "loaded", title: "Loading", enabled: false) : nil }
        return .init(cuda: cudaChoice, modelHint: modelHint, modelMood: modelMood, contextHint: auto ? "Largest fit" : "Fixed size",
                     explanation: explanation, tiles: tiles, tilesNote: tilesNote, status: status, statusMood: mood,
                     warnings: warnings, details: details,
                     primary: selectedModel == nil ? nil : primaryAction,
                     more: all.filter { !["save", "run", "start", "checkAll", "stopChecks"].contains($0.id) } + (run == nil ? [] : [save].compactMap { $0 }))
    }

    private func needIn(p: Preview, _ memory: String) -> Double? {
        guard p.answer != "incomplete" else { return nil }
        let matching = p.estimated_bars.filter { $0.memory == memory && !$0.parts.isEmpty }
        return matching.isEmpty ? nil : matching.reduce(0) { $0 + $1.bytes }
    }

    private func studioStatus(_ p: Preview?) -> (String, Studio.Mood) {
        guard choices != nil, let m = selectedModel else { return ("", .muted) }
        if choiceIsPrimary, primary?.loaded == true { return ("Already loaded", .good) }
        if choiceIsPrimary, primary?.loading == true { return ("Primary is loading", .muted) }
        if !m.complete { return ("Files missing on disk", .warn) }
        switch check {
        case .checking(let a) where a == Asked(path: m.path, context: context): return ("Asking Runner's fit…", .muted)
        case .released(let a) where a == Asked(path: m.path, context: context) && p == nil:
            return ("Memory released. Recheck selected model.", .muted)
        case .failed(let a, _) where a == Asked(path: m.path, context: context): return ("Runner's fit could not be asked", .warn)
        default: break
        }
        guard let p else { return ("Fit not checked", .muted) }
        if let why = p.shortage {
            let prefix = p.chosen?.may_page == true ? "No preset size fits in memory now. " : ""
            return (prefix + why, .warn)
        }
        if p.chosen?.may_page == true {
            if p.answer == "partial_gpu" { return (Self.unconfirmedSplit, .warn) }
            return ("No preset size fits in memory now; a start would page", .warn)
        }
        let size = p.context.map { " at " + String($0) + " tokens" } ?? ""
        switch p.answer {
        case "fits", "fits_with_kv": return ((p.hostExperts ? "Fits with GPU + RAM" : "Fits") + size, .good)
        case "partial_gpu": return ("Some layers on the CPU" + size + ", slower", .warn)
        case "pages": return ("Would page from disk" + size, .warn)
        case "incomplete": return ("Incomplete estimate", .warn)
        default: return (Self.verdict(p.answer) + size, .warn)
        }
    }

    func studioModels() -> [Studio.Model] {
        guard let choices else { return [] }
        let order = modelOptions().map(\.id)
        return order.compactMap { id in choices.models.first { $0.path == id } }.filter { m in
            (browser.family == "All" || family(m) == browser.family) && browser.matches(Self.name(m) + " " + (m.repo ?? ""))
        }.map { m in
            var detail: [String] = []
            if let kind = family(m) { detail.append(kind) }
            if let repo = m.repo { detail.append(RunnerControl.shown(repo)) }
            let verdict = atAuto(m.path)
            if let cap = metadata[m.path]?.extendedAbove { detail.append("Runner limit " + String(cap) + " by default") }
            else if let trained = verdict?.trained_context { detail.append("trained for " + String(trained) + " tokens") }
            if let verdict, verdict.placement != "Fits", verdict.chosen?.may_page == false {
                detail.append(verdict.placement)
            }
            detail.append(modelWords(m))
            let mood: Studio.Mood
            switch rank(m) {
            case 0: mood = .good
            case 1: mood = .muted
            default: mood = .warn
            }
            return .init(id: m.path, title: Self.name(m), detail: detail.joined(separator: " · "),
                         size: m.bytes.map { Self.gib(Double($0)) + " GiB" } ?? "size not known", selected: m.path == model, mood: mood)
        }
    }

    func studio(at now: Date, controls: Bool) -> Studio {
        let count = choices.map { c in String(c.models.count) + (c.models.count == 1 ? " model" : " models") + " on this computer" } ?? ""
        func folder(_ path: String?, file: Bool) -> URL? {
            guard let path, path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: !file)
            return file ? url.deletingLastPathComponent() : url
        }
        return .init(modelFolder: folder(selectedModel?.path, file: true), cacheFolder: folder(choices?.cache_root, file: false),
                     transfers: transfers, downloadNotice: downloadNotice, browser: browserView(controls: controls),
                     playback: controls ? playback : [], header: studioHeader(), meters: studioMeters(at: now), setup: studioSetup(controls: controls),
                     models: studioModels(), modelsCount: count,
                     command: (browser.discover ? onlineEstimate : answer)?.launch?.command, diagnostics: diagnostics(at: now))
    }

    // MARK: buttons

    /// The profile a save would use as it is: one of the model's own whose context is the one chosen.
    func reusableProfile() -> String? {
        guard let model else { return nil }
        return savedProfile(path: model, context: context)?.profile_id
    }

    /// The choice is what Primary is: its profile, with Primary not elsewhere.
    var choiceIsPrimary: Bool {
        primary?.elsewhere == nil && primary?.profile != nil && reusableProfile() == primary?.profile
    }

    /// The revision of the saved profile that the current answer was asked about, to be found unchanged at a press.
    var checkedRevision: UInt64? {
        guard let q = answer?.question, q.profile_id == reusableProfile() else { return nil }
        return q.revision
    }

    /// The name a new profile from the tab gets: the file's name without `.gguf`, in the letters a profile's name may
    /// have, made unique among the saved ones.
    func newProfileName() -> String? {
        guard let m = selectedModel else { return nil }
        let file = m.name ?? URL(fileURLWithPath: m.path).lastPathComponent
        return profileName(file: file, context: context)
    }

    func profileName(file: String, context: Context) -> String? {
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
            return [.init(id: "list", title: "Load local models", enabled: !listing)]
        }
        let listTitle = choices?.earlier_runner.map { "Use earlier Runner " + RunnerControl.shown($0) } ?? "Refresh local models"
        var out: [RunnerLocalView.Action] = [.init(id: "list", title: listTitle, enabled: !listing && checkingAll == nil)]
        if choices?.runner_version == nil && choices?.earlier_runner == nil {
            if let installer {
                out.append(.init(id: "install", title: installer.title, enabled: !listing))
            } else {
                out.append(.init(id: "versions", title: "Install Runner…", enabled: !listing))
            }
        }
        let busy: Bool = { if case .checking = check { return true }; return checkingAll != nil }()
        let complete = selectedModel?.complete == true
        out.append(.init(id: "check", title: "Recheck selected model", enabled: complete && !busy))
        if let progress = checkingAll {
            out.append(.init(id: "stopChecks", title: "Stop checking (\(progress.done) of \(progress.total))", enabled: true))
        } else {
            out.append(.init(id: "checkAll", title: "Analyze what models fit this machine", enabled: !busy && choices?.models.contains { $0.complete } == true))
        }
        let blocked = primary?.elsewhere != nil || primary?.revision == nil
        let checked = saveRefusal() == nil
        out.append(.init(id: "save", title: "Set as default model", enabled: complete && !blocked && checked && !busy && newOrReused != nil))
        if !choiceIsPrimary, complete, !blocked {
            let active = transportServer.map { !Self.holdsNothing($0) } ?? (primary?.loaded == true || primary?.loading == true)
            if !active {
                out.append(.init(id: "run", title: "Start model", enabled: checked && !busy && newOrReused != nil && !transportBusy))
            }
        }
        // Start goes with the choice only when that choice is Primary already and its fit was checked as above.
        if choiceIsPrimary, primary?.loaded != true, primary?.loading != true {
            out.append(.init(id: "start", title: "Start default model", enabled: checked && !busy))
        }
        return out
    }

    /// Why the checked answer for the choice keeps Set as default model off, or nil when it lets it go: a fit, or a
    /// checked split with some layers on the CPU. Paging, a failure to fit and an incomplete estimate
    /// are each said in their own words.
    func saveRefusal() -> String? {
        if listing || listProblem != nil { return "Refresh the model list first." }
        if choiceIsPrimary && primary?.state == "paused" { return "Press Play above to resume Primary." }
        guard let p = answer else { return "Recheck the selected model before setting it as the default." }
        if let why = p.shortage { return why }
        if p.chosen?.may_page == true {
            if p.answer == "partial_gpu" { return "Check a fixed context size to use CPU and GPU together." }
            return "No preset size fits in memory now, so Set as default model is off here. A profile that may page can be saved in Developer/advanced options."
        }
        switch p.answer {
        case "fits", "fits_with_kv", "partial_gpu": return nil
        case "pages": return "Runner says this would page from disk, so Set as default model is off here. Choose a smaller context or another model."
        case "incomplete": return "Runner's estimate is incomplete, so Set as default model is off until a check completes."
        default: return "Runner says this does not fit, so Set as default model is off here. Choose a smaller context or another model."
        }
    }

    private var newOrReused: String? { reusableProfile() ?? newProfileName() }

    func note() -> String? {
        guard choices != nil, selectedModel?.complete == true else { return nil }
        if case .checking = check { return "Choosing a model or a context asks Runner's fit about it and changes nothing." }
        if choiceIsPrimary, primary?.loaded == true { return "This is what Primary serves now." }
        if choiceIsPrimary, primary?.loading == true { return "Primary is loading this now." }
        if let elsewhere = primary?.elsewhere {
            return "Set as default model is off while Primary is " + RunnerControl.shown(elsewhere) + ". Change that in Developer/advanced options."
        }
        if primary?.revision == nil { return "Set as default model needs the configured roles, which could not be read." }
        if let refusal = saveRefusal() { return refusal }
        let ctx = context == .auto ? "context Auto" : "context " + context.id
        var text: String
        if let reuse = reusableProfile() {
            text = "Use profile " + RunnerControl.shown(reuse) + " as Primary for new panes."
        } else if let name = newProfileName() {
            text = "Save profile " + RunnerControl.shown(name) + " (" + ctx + ", KV and GPU layers Runner's choice, one slot) and use it as Primary for new panes."
        } else {
            return "No free profile name for this model. Save one in Developer/advanced options."
        }
        if actions().contains(where: { $0.id == "run" && $0.enabled }) {
            return text + " This applies only to Set as default model."
        }
        text += " Nothing starts"
        if let serving = primary?.serving, primary?.loaded == true || primary?.loading == true {
            text += ", and " + RunnerControl.shown(serving) + " keeps running for its panes"
        }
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
    /// The same, grouped as the Studio layout draws it.
    public let studio: Studio
}

extension RunnerLocalView {
    /// The Runner tab as the Studio layout groups it: a header for Primary, one meter card for each pool and the
    /// disk, the model setup with Runner's estimated load, and the list of local models. Made from the same state,
    /// with the same words, as the rest of `RunnerLocalView`.
    public struct Studio: Equatable, Sendable {
        public enum Mood: Equatable, Sendable { case good, plain, muted, warn }

        public struct Header: Equatable, Sendable {
            public let title: String
            public let state: String?
            public let mood: Mood
            public let detail: String
        }

        public struct Meter: Equatable, Sendable {
            public enum Part: Equatable, Sendable { case runner, other, used }
            public struct Segment: Equatable, Sendable {
                public let part: Part
                public let fraction: Double
            }
            public struct Legend: Equatable, Sendable {
                public let part: Part
                public let text: String
            }
            public let title: String
            /// The pool's size, as words: "64 GiB". Nil when not known.
            public let total: String?
            /// What is free, the large figure: "41.4". Nil when not known.
            public let figure: String?
            public let unit: String
            /// Measured use from the left, as fractions of the total. Empty for a pool with no numbers.
            public let segments: [Segment]
            /// Runner's estimate for the choice, drawn from where the use ends.
            public let estimate: Double?
            public let estimateFits: Bool
            public let legend: [Legend]
            /// What the numbers do not say by themselves: why there are none, their age, an estimate's source.
            public let notes: [Line]
        }

        public struct Tile: Equatable, Sendable {
            public let title: String
            /// "6.2", or "–" when nothing is known.
            public let figure: String
        }

        public struct Setup: Equatable, Sendable {
            public var cuda: Bool? = nil
            public let modelHint: String
            public let modelMood: Mood
            public let contextHint: String
            public let explanation: String
            public let tiles: [Tile]
            /// Beside the tiles' heading: whose estimate, and when.
            public let tilesNote: String
            public let status: String
            public let statusMood: Mood
            /// What must not be missed about the choice, shown always.
            public let warnings: [Line]
            /// Runner's answer in full, for a part that opens: the sizes asked, the estimate's parts and its source.
            public let details: [Line]
            /// The main button: Set as default model, Start Primary, or Loaded (off) when the choice is what runs.
            public let primary: Action?
            /// The others: List, Check fit, Check fits or Stop checking.
            public let more: [Action]
        }

        public struct Model: Equatable, Sendable {
            public let id: String
            public let title: String
            public let detail: String
            public let size: String
            public let selected: Bool
            public let mood: Mood
        }

        public let modelFolder, cacheFolder: URL?
        public let transfers: [Transfer]
        public let downloadNotice: String?
        public let browser: Browser
        public let playback: [Action]
        public let header: Header
        public let meters: [Meter]
        public let setup: Setup
        public let models: [Model]
        public let modelsCount: String
        public let command: String?
        public var commandNote: String {
            let note = "PORT and PID are assigned at launch. Auto rechecks available memory."
            return browser.discover ? note + " MODEL_DIR is the future download folder." : note
        }
        public let diagnostics: String
    }
}
