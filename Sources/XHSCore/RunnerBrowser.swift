import Foundation

/// A size screen is local. Only a separate, explicit header check can confirm a fit.
struct RunnerCatalogModel: Equatable, Decodable, Sendable {
    let spec: String
    let files: [String]
    let bytes: UInt64
    let architecture: String
    let sparse: Bool

    var title: String { String(spec.split(separator: ":").last ?? "") }
    // Strip only a recognized final quantization. A shared repository
    // alone does not establish that two files hold the same model.
    var group: String {
        let lower = title.lowercased()
        for sep in lower.indices.reversed() where lower[sep] == "-" || lower[sep] == "." {
            let suffix = lower[lower.index(after: sep)...]
            let quant = suffix.split(separator: "-").first ?? ""
            let digits = quant.drop(while: { $0 == "i" || $0 == "q" })
            if ["f16", "bf16", "f32"].contains(quant) ||
                ((quant.hasPrefix("q") || quant.hasPrefix("iq")) && digits.first?.isNumber == true) {
                let stem = String(lower[..<sep])
                let base = stem.hasSuffix("-ud") ? String(stem.dropLast(3)) : stem
                let tail = String(suffix.dropFirst(quant.count))
                return String(spec.prefix { $0 != ":" }) + ":" + base + tail + "/" + architecture + "/" + family
            }
        }
        return spec
    }

    var family: String { sparse ? "MoE" : "Dense" }
    func matches(_ model: RunnerLocal.Choices.Model) -> Bool {
        guard let file = files.first else { return false }
        let name = URL(fileURLWithPath: model.path).lastPathComponent
        let repo = String(spec.prefix { $0 != ":" }).lowercased()
        return name.caseInsensitiveCompare(URL(fileURLWithPath: file).lastPathComponent) == .orderedSame
            && (model.repo == nil || model.repo?.lowercased() == repo || model.repo?.lowercased() == repo.replacingOccurrences(of: "/", with: "--"))
    }
}

struct RunnerBrowser: Sendable {
    struct Result: Sendable {
        let detail: String
        var download: RunnerDownload?
        var rejected = false
        var preview: RunnerLocal.Preview?
        var downloadBytes: UInt64?
    }

    var discover = false
    var search = ""
    var context = RunnerLocal.Context.auto
    var extended = false
    var information: [String: RunnerLocal.Preview.Fit.Model] = [:]
    var family = "All"

    func matches(_ name: String) -> Bool {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || name.localizedCaseInsensitiveContains(query)
    }

    func checked(_ item: RunnerCatalogModel, cuda: Bool, question: RunnerDownload.Selection?,
                 preview: RunnerLocal.Preview?, downloadBytes: UInt64?, diskShort: Bool) -> Result {
        // An early failure has neither pinned files nor a chosen context. It can never authorize a download.
        if let p = preview, p.answer == "incomplete", let problem = p.missing.first {
            return .init(detail: RunnerControl.shown(problem.message), preview: p)
        }
        guard let selection = question?.accepted(for: item.spec), selection.files == item.files else {
            return .init(detail: "Cannot verify the exact files. Check the repository.")
        }
        guard let p = preview, let q = p.question,
              q.context_mode != nil, q.matches(context),
              q.qwen4_extended_context == extended, q.inkling2_cuda == (cuda && p.cuda_opt_in == true) else {
            return .init(detail: "Cannot confirm this context and device plan. Refresh Runner and check again.")
        }
        let bytes = downloadBytes ?? item.bytes
        if diskShort {
            return .init(detail: "Free up disk space", rejected: true, preview: p, downloadBytes: bytes)
        }
        if p.answer == "will_not_load", !["no_memory", "mtp_partial_split"].contains(p.fit?.refusal?.code ?? "") {
            let why = p.fit?.refusal?.message.map(RunnerControl.shown) ?? "Runner cannot load this model."
            return .init(detail: why, rejected: true, preview: p, downloadBytes: bytes)
        }
        if let why = p.shortage {
            return .init(detail: why, rejected: true, preview: p, downloadBytes: bytes)
        }
        let size = p.context.map { " · " + String($0) + " tokens" } ?? ""
        switch p.answer {
        case "fits", "fits_with_kv", "partial_gpu":
            if p.chosen?.may_page == true {
                let why = p.answer == "partial_gpu" ? RunnerLocal.unconfirmedSplit : "Auto could not confirm a fit. Check a fixed size."
                return .init(detail: why, rejected: true, preview: p, downloadBytes: bytes)
            }
            guard let tokens = p.context, tokens > 0, q.context == tokens,
                  tokens <= (p.trained_context ?? Int.max) else {
                return .init(detail: "Choose a supported context.", rejected: true, preview: p, downloadBytes: bytes)
            }
            return .init(detail: p.placement + size, download: selection, preview: p, downloadBytes: bytes)
        case "pages", "does_not_fit", "will_not_load":
            return .init(detail: "Insufficient memory now" + size, rejected: true, preview: p, downloadBytes: bytes)
        default:
            return .init(detail: p.missing.first.map { RunnerControl.shown($0.message) } ?? "Fit unknown. Retry the header check.", preview: p)
        }
    }

    func settings(cuda: Bool) -> [String: Any] {
        var settings: [String: Any] = ["cuda_opt_in": cuda, "qwen4_extended_context": extended]
        switch context {
        case .auto: settings["context"] = "auto"
        case .tokens(let n): settings["context"] = n
        }
        return settings
    }

    mutating func invalidate() {
        results.removeAll()
        confirmedOnly = false
        notice = nil
    }

    var order = "Fit first"
    var results: [String: Result] = [:]
    var selected: String?
    var progress: String?
    var notice: String?
    var confirmedOnly = false
    static let families = ["All", "MoE", "Dense"]
    static let orders = ["Fit first", "Name", "Smallest", "Largest"]

    func earlier(_ a: (String, UInt64?, Int), _ b: (String, UInt64?, Int)) -> Bool {
        switch order {
        case "Smallest", "Largest":
            if a.1 != b.1 {
                guard let first = a.1 else { return false }
                guard let second = b.1 else { return true }
                return order == "Smallest" ? first < second : first > second
            }
        case "Name": break
        default: if a.2 != b.2 { return a.2 < b.2 }
        }
        return a.0.localizedStandardCompare(b.0) == .orderedAscending
    }
}

extension RunnerLocalView.Studio {
    public struct Browser: Equatable, Sendable {
        public let discover: Bool
        public let selection: String?
        public var tabs: [RunnerLocalView.Option] {
            [.init(id: "local", title: "On device"), .init(id: "discover", title: "Discover")]
        }
        public let search: String
        public let selected: String?
        public let variants, contexts: [RunnerLocalView.Option]
        public let context: String
        public let families, orders: [RunnerLocalView.Option]
        public let family, order: String
        public let analyze: RunnerLocalView.Action?
        public let rows: [Model]
        public let count, hint: String
        public let confirmedOnly: Bool
        public var scrollKey: String { search + "/" + family + "/" + order + (confirmedOnly ? "/verified" : "") }
        public let notice: String?
        public let checks, transfers: [RunnerLocalView.Action]
    }
}

extension RunnerLocal {
    func family(_ m: Choices.Model) -> String? {
        if let sparse = metadata[m.path]?.sparse { return sparse ? "MoE" : "Dense" }
        return choices?.catalog?.first { $0.matches(m) }?.family
    }

    var onlineItem: RunnerCatalogModel? {
        guard let key = browser.selected else { return nil }
        return choices?.catalog?.first { $0.spec == key }
    }

    var onlineResult: RunnerBrowser.Result? {
        browser.selected.flatMap { browser.results[$0] }
    }

    var onlineEstimate: Preview? { onlineResult?.preview }

    // A sparse file can exceed memory. Only Runner can size its active experts.
    // Free memory is transient, so it only changes the unchecked hint.
    var candidates: [RunnerCatalogModel] {
        guard let choices, let entries = choices.catalog else { return [] }
        let machine = readings.machine
        let gpu = unified ? 0 : machine?.gpus.compactMap { $0.vram_total_bytes?.bytes() }.max() ?? 0
        let capacity = machine?.ram_total_bytes.bytes().map { $0 + gpu }
        let active = downloading
        return entries.filter { item in
            if active.contains(item.spec) || !browser.matches(item.spec) { return false }
            if browser.family != "All" && item.family != browser.family { return false }
            if let total = choices.total_disk_bytes, item.bytes > total { return false }
            if !item.sparse, let capacity, Double(item.bytes) > capacity { return false }
            return !choices.models.contains { $0.complete && item.matches($0) }
        }
    }

    private func onlineRank(_ item: RunnerCatalogModel) -> Int {
        guard let result = browser.results[item.spec] else { return 2 }
        if result.download == nil { return result.rejected ? 3 : 2 }
        return result.preview?.answer == "partial_gpu" ? 1 : 0
    }

    func browserView(controls: Bool) -> RunnerLocalView.Studio.Browser {
        typealias Action = RunnerLocalView.Action
        typealias Option = RunnerLocalView.Option
        let b = browser
        let all = candidates
        let visible = all.filter { !b.confirmedOnly || b.results[$0.spec]?.download != nil }
        let groups = Dictionary(grouping: visible, by: \.group).mapValues { list in
            list.sorted { a, c in
                (onlineRank(a), a.bytes, a.spec) < (onlineRank(c), c.bytes, c.spec)
            }
        }
        let models = groups.values.compactMap { group in
            group.first { $0.spec == b.selected } ?? group.first
        }.sorted { a, c in
            b.earlier((a.spec, a.bytes, onlineRank(a)), (c.spec, c.bytes, onlineRank(c)))
        }
        let availableGPU = unified ? 0 : readings.machine?.gpus.compactMap { device -> Double? in
            guard let total = device.vram_total_bytes?.bytes(), let used = device.vram_used_bytes?.bytes() else { return nil }
            return max(0, total - used)
        }.max() ?? 0
        let available = readings.machine?.ram_available_bytes.bytes(allowEstimate: unified).map { $0 + availableGPU }
        let rows: [Studio.Model] = models.map { item in
            let result = b.results[item.spec]
            var hint = result?.detail ?? "Unchecked"
            if let free = choices?.free_disk_bytes, free < (result?.downloadBytes ?? item.bytes) { hint = "Free up disk space" }
            else if result == nil, let available, Double(item.bytes) > available {
                hint = item.sparse ? "Check working set online" : "Memory in use · unchecked"
            }
            let count = groups[item.group]?.count ?? 1
            let sizes = count > 1 ? " · \(count) sizes" : ""
            let repo = RunnerControl.shown(String(item.spec.prefix { $0 != ":" }))
            return .init(id: "hub:" + item.spec, title: RunnerControl.shown(item.title),
                         detail: item.family + sizes + " · " + hint + " · " + repo,
                         size: Self.gib(Double(item.bytes)) + " GiB", selected: b.selected == item.spec,
                         mood: result?.download != nil ? .good : .muted)
        }
        let group = onlineItem.flatMap { groups[$0.group] } ?? []
        let variants = group.map { item in
            let label = item.spec == group.first?.spec && group.count > 1
                ? (onlineRank(item) < 2 ? "Recommended fit · " : (onlineRank(item) == 2 ? "Smallest unchecked · " : "")) : ""
            return Option(id: item.spec, title: label + Self.gib(Double(item.bytes)) + " GiB · " + RunnerControl.shown(item.title))
        }
        var checks: [Action] = []
        if let progress = b.progress {
            checks.append(.init(id: "cancelCatalog", title: "Cancel · " + progress, enabled: true))
        } else if !all.isEmpty {
            checks.append(.init(id: "verifyCatalog", title: "Check \(all.count) online", enabled: !listing && checkingAll == nil && !b.extended))
            checks.append(.init(id: "confirmed", title: b.confirmedOnly ? "Show all" : "Verified fits only", enabled: true))
        }
        let hint = choices?.catalog == nil ? "Load local models to read the bundled catalog."
            : "Online checks read headers only. MoE models can use less memory than their file size."
        let info = b.selected.flatMap { b.information[$0] }
        var sizes = Self.sizes(trained: info?.trained)
        if let cap = info?.extendedAbove, !sizes.contains(cap) { sizes.append(cap); sizes.sort(by: >) }
        let contexts = [Option(id: "auto", title: "Auto · largest fitting size")] + sizes.map { size in
            Option(id: String(size), title: String(size) + (size > (info?.extendedAbove ?? Int.max) ? " · extended (experimental)" : ""))
        }
        var transfers = pulls.filter { !$0.finished }.map { op in
            Action(id: "cancel:" + op.operation_id, title: "Cancel " + RunnerControl.shown(String((op.target ?? "download").split(separator: ":").last ?? "download")), enabled: true)
        }
        if retryDownload != nil { transfers.append(.init(id: "retry", title: "Retry download", enabled: true)) }
        let selection = b.discover ? onlineItem.map { RunnerControl.shown($0.title) } : selectedModel.map { Self.name($0) }
        return .init(discover: b.discover, selection: selection, search: b.search, selected: b.selected, variants: variants,
                     contexts: contexts, context: b.context.id,
                     families: RunnerBrowser.families.map { .init(id: $0, title: $0) },
                     orders: RunnerBrowser.orders.map { .init(id: $0, title: "Sort · " + $0) },
                     family: b.family, order: b.order,
                     analyze: controls ? actions().first { ["checkAll", "stopChecks"].contains($0.id) } : nil,
                     rows: rows, count: String(models.count), hint: hint, confirmedOnly: b.confirmedOnly,
                     notice: b.notice, checks: checks, transfers: transfers)
    }
}
