import Foundation

/// A size screen is local. Only a separate, explicit header check can confirm a fit.
struct RunnerCatalogModel: Equatable, Decodable, Sendable {
    let spec: String
    let files: [String]
    let bytes: UInt64
    let architecture: String
    let sparse: Bool

    var title: String { String(spec.split(separator: ":").last ?? "") }
    var family: String { sparse ? "MoE" : "Dense" }
    func matches(_ model: RunnerLocal.Choices.Model) -> Bool {
        guard let file = files.first else { return false }
        let name = URL(fileURLWithPath: model.path).lastPathComponent
        return name.caseInsensitiveCompare(URL(fileURLWithPath: file).lastPathComponent) == .orderedSame
            && (model.repo == nil || model.repo == String(spec.prefix { $0 != ":" }))
    }
}

struct RunnerBrowser: Sendable {
    struct Result: Sendable {
        let detail: String
        var download: RunnerDownload?
        var rejected = false
    }

    var family = "All"
    var order = "Fit first"
    var page = 0
    var results: [String: Result] = [:]
    var selected: String?
    var progress: String?
    var notice: String?
    var confirmedOnly = false
    static let pageSize = 5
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
        public let families, orders: [RunnerLocalView.Option]
        public let family, order: String
        public let analyze: RunnerLocalView.Action?
        public let rows: [Model]
        public let count, hint: String
        public let notice: String?
        public let navigation, checks: [RunnerLocalView.Action]
    }
}

extension RunnerLocal {
    func family(_ m: Choices.Model) -> String? {
        if let sparse = metadata[m.path]?.sparse { return sparse ? "MoE" : "Dense" }
        return choices?.catalog?.first { $0.matches(m) }?.family
    }

    /// Reject impossible file sizes before asking for any headers. Do not
    /// count unified memory twice or silently substitute zero for unknowns.
    var candidates: [RunnerCatalogModel] {
        guard let choices, let entries = choices.catalog else { return [] }
        let machine: RunnerReadings.Machine?
        switch readings {
        case .live(let live): machine = live.machine
        case .once(let reading): machine = reading
        default: machine = nil
        }
        let gpu = unified ? 0 : machine?.gpus.compactMap { device -> Double? in
            guard let total = device.vram_total_bytes?.bytes(), let used = device.vram_used_bytes?.bytes() else { return nil }
            return max(0, total - used)
        }.max() ?? 0
        let capacity = machine?.ram_available_bytes.bytes().map { $0 + gpu }
        let active = downloading
        return entries.filter { item in
            if active.contains(item.spec) { return false }
            if browser.family != "All" && item.family != browser.family { return false }
            if let free = choices.free_disk_bytes, item.bytes > free { return false }
            if let capacity, Double(item.bytes) > capacity { return false }
            return !choices.models.contains { $0.complete && item.matches($0) }
        }
    }

    func browserView(controls: Bool) -> RunnerLocalView.Studio.Browser {
        typealias Action = RunnerLocalView.Action
        let b = browser
        let all = candidates
        let visible = all.filter { item in
            let check = b.results[item.spec]
            return b.confirmedOnly ? check?.download != nil : check?.rejected != true
        }.sorted { a, c in
            b.earlier((a.title, a.bytes, b.results[a.spec]?.download == nil ? 1 : 0),
                      (c.title, c.bytes, b.results[c.spec]?.download == nil ? 1 : 0))
        }
        let size = RunnerBrowser.pageSize
        let page = min(b.page, max(0, visible.count - 1) / size)
        let rows: [Studio.Model] = visible.dropFirst(page * size).prefix(size).map { item in
            let result = b.results[item.spec]
            return .init(id: "hub:" + item.spec, title: RunnerControl.shown(item.title),
                         detail: item.family + " · " + (result?.detail ?? "Check headers for fit"),
                         size: Self.gib(Double(item.bytes)) + " GiB", selected: b.selected == item.spec,
                         mood: result?.download != nil ? .good : .muted)
        }
        var navigation: [Action] = []
        if visible.count > size {
            navigation.append(.init(id: "prev", title: "Previous", enabled: page > 0))
            navigation.append(.init(id: "next", title: "Next", enabled: (page + 1) * size < visible.count))
        }
        let shown = visible.count > size ? "\(page * size + 1)–\(page * size + rows.count) of " : ""
        var checks: [Action] = []
        if let progress = b.progress {
            checks.append(.init(id: "cancelCatalog", title: "Cancel · " + progress, enabled: true))
        } else if !all.isEmpty {
            checks.append(.init(id: "verifyCatalog", title: "Check \(all.count) online", enabled: !listing && checkingAll == nil))
            checks.append(.init(id: "confirmed", title: b.confirmedOnly ? "Show candidates" : "Verified fits only", enabled: true))
        }
        if let key = b.selected, b.results[key]?.download != nil, b.progress == nil, visible.contains(where: { $0.spec == key }) {
            checks.append(.init(id: "download", title: "Download selected", enabled: true))
        }
        let hint = choices?.catalog == nil ? "Load the local model list with an updated controller to browse Runner’s catalog."
            : "Filtered by file size and available memory. Select a model to check its headers online at 4,096 tokens. No weights are downloaded."
        return .init(families: RunnerBrowser.families.map { .init(id: $0, title: $0) },
                     orders: RunnerBrowser.orders.map { .init(id: $0, title: "Sort · " + $0) },
                     family: b.family, order: b.order,
                     analyze: controls ? actions().first { ["checkAll", "stopChecks"].contains($0.id) } : nil,
                     rows: rows, count: shown + String(visible.count), hint: hint, notice: b.notice,
                     navigation: navigation, checks: checks)
    }
}
