import Foundation

public struct SourceInfo {
    public var commit: String
    public var localChanges: Bool

    /// Reads the commit of the repository holding the plan. Read-only: no index refresh, no locks.
    public static func read(plan: URL) -> SourceInfo {
        let dir = plan.deletingLastPathComponent().path
        guard let head = git(["-C", dir, "rev-parse", "HEAD"]) else { return SourceInfo(commit: "unknown", localChanges: false) }
        let status = git(["-C", dir, "status", "--porcelain", "--", plan.lastPathComponent]) ?? ""
        return SourceInfo(commit: head, localChanges: !status.isEmpty)
    }

    private static func git(_ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["--no-optional-locks"] + arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// What one import did, for the CLI and for the app's Import Plan.
public struct ImportOutcome {
    public var result: ImportResult
    public var accounting: Accounting
    public var check: CheckResult
    public var archiveFiles: Int
    public var report: URL

    /// The lines both of them show.
    public var summary: [String] {
        [
            "imported \(result.items.count) items and \(result.notes.count) notes",
            "byte accounting: \(accounting.passed ? "PASS" : "FAIL"), \(accounting.bytes) of \(accounting.sourceBytes) bytes in \(accounting.spans) spans",
            "retired IDs: \(result.retired.files.count) from \(archiveFiles) archive files",
            "ambiguity register: \(result.ambiguities.count) entries, see \(report.path)",
        ]
    }

    /// Imports a plan file, reads it back from disk, and writes the report beside the store's files.
    /// With `requireEmpty` the destination must be an empty folder; otherwise a previous import is replaced.
    public static func run(plan: URL, archive: URL?, out: URL, readOnly: Bool, requireEmpty: Bool, name: String? = nil) throws -> ImportOutcome {
        if requireEmpty { try StoreFolder.requireEmpty(out) }
        guard let data = FileManager.default.contents(atPath: plan.path) else { throw StoreError("cannot read \(plan.path)") }
        let source = [UInt8](data)
        let info = SourceInfo.read(plan: plan)
        let files = try archive.map { try ArchiveFile.read($0, excluding: source) } ?? []
        let result = try Importer.run(source: source, commit: info.commit, archive: files)
        try result.write(to: out, readOnly: readOnly, name: name)
        let store = try Store.load(out)
        let accounting = Accounting.verify(store, source: source)
        let check = store.check()
        let report = out.appendingPathComponent("import-report.md")
        let text = result.report(accounting: accounting, check: check, source: info, planName: plan.lastPathComponent)
        try Data(text.utf8).write(to: report)
        return ImportOutcome(result: result, accounting: accounting, check: check, archiveFiles: files.count, report: report)
    }
}

extension ImportResult {
    /// Replaces a previous read-only import, and nothing else. A folder is an import's own to replace
    /// only when it carries the READONLY marker: an editable plan that has no change log yet holds
    /// exactly the files an import writes, so the file names alone cannot tell the two apart.
    public func write(to dir: URL, readOnly: Bool = true, name: String? = nil) throws {
        let fm = FileManager.default
        // Render everything first, so a value that cannot be written leaves the directory untouched.
        let itemFiles = try items.map { ("items/\($0.project)/\($0.id).md", try $0.rendered()) }
        let noteFiles = try notes.map { ("notes/\($0.name).md", try $0.rendered()) }
        let owned: Set<String> = ["items", "notes", "import-report.md", RetiredIDs.fileName, StoreMarker.readOnly, StoreMarkerFile.fileName]
        if fm.fileExists(atPath: dir.path) {
            let present = try fm.contentsOfDirectory(atPath: dir.path).filter { $0 != ".DS_Store" }
            let foreign = present.filter { !owned.contains($0) }
            if StoreFolder.isStore(dir), !present.contains(StoreMarker.readOnly) {
                throw FrontMatterError("\(dir.path) is a plan that can be edited, not a read-only import. An import never replaces it; import into an empty folder.")
            }
            if !foreign.isEmpty {
                throw FrontMatterError("\(dir.path) holds files an import did not write: \(foreign.sorted().joined(separator: ", "))")
            }
            if !present.isEmpty, !present.contains(StoreMarker.readOnly) {
                throw FrontMatterError("\(dir.path) is not empty and is not a read-only import. An import replaces only its own earlier output.")
            }
            for name in present { try fm.removeItem(at: dir.appendingPathComponent(name)) }
        }
        // A plan that names no project still makes a plan folder: items/ is what a folder is known by.
        try fm.createDirectory(at: dir.appendingPathComponent("items"), withIntermediateDirectories: true)
        for project in items where project.kind == .project {
            try fm.createDirectory(at: dir.appendingPathComponent("items/\(project.id)"), withIntermediateDirectories: true)
        }
        try fm.createDirectory(at: dir.appendingPathComponent("notes"), withIntermediateDirectories: true)
        for (path, bytes) in itemFiles + noteFiles {
            try Data(bytes).write(to: dir.appendingPathComponent(path))
        }
        try Data(retired.rendered().utf8).write(to: dir.appendingPathComponent(RetiredIDs.fileName))
        try StoreFolder.writeMarker(dir, name: name ?? dir.lastPathComponent)
        // By default an import is a record of the plan, and `make trial` makes a copy to edit.
        if readOnly {
            try Data("Written by bocka import. Edit a trial copy instead.\n".utf8).write(to: dir.appendingPathComponent(StoreMarker.readOnly))
        }
    }

    public func report(accounting: Accounting, check: CheckResult, source: SourceInfo, planName: String) -> String {
        var text = "# Import report\n\n"
        text += "Source: `\(planName)`, commit `\(commit)`, sha256 `\(sourceSHA256)`, \(sourceLines) lines, \(sourceBytes) bytes.\n"
        if source.localChanges { text += "\nWARNING: the source file has uncommitted changes, so the commit above does not describe it. The sha256 does.\n" }

        text += "\n## Byte accounting\n\n"
        text += accounting.passed ? "PASS. " : "FAIL. "
        text += "Read back from disk: \(accounting.spans) spans (\(items.filter { $0.definedIn == nil && $0.sourceLines != nil }.count) items, \(notes.count) notes) cover \(accounting.lines) lines and \(accounting.bytes) of \(accounting.sourceBytes) bytes. Concatenated in source order they \(accounting.passed ? "equal" : "do NOT equal") the source file.\n"
        for problem in accounting.problems { text += "- \(problem)\n" }

        text += "\n## Counts\n\n| Project | Segment | Category | Assignment | Total | Open | Partial | Done | In another item's span |\n|---|---|---|---|---|---|---|---|---|\n"
        for project in items where project.kind == .project {
            let own = items.filter { $0.project == project.id && $0.kind != .project }
            func kinds(_ k: ItemKind) -> Int { own.filter { $0.kind == k }.count }
            func states(_ s: ItemStatus) -> Int { own.filter { $0.status == s }.count }
            text += "| \(project.id) \(project.title) | \(kinds(.segment)) | \(kinds(.category)) | \(kinds(.assignment)) | \(own.count) | \(states(.open)) | \(states(.partial)) | \(states(.done)) | \(own.filter { $0.definedIn != nil }.count) |\n"
        }
        text += "\nNotes: \(notes.count). Items with a size: \(items.filter { $0.size != nil }.count). Items with markers: \(items.filter { !$0.markers.isEmpty }.count). Titles cut at the length cap: \(truncatedTitles). Mentions expanded from an elided form such as S11.9.9/.30: \(expandedMentions).\n"

        text += "\n## Check\n\n\(check.errors.count) errors, \(check.warnings.count) warnings, \(check.conflicts.count) conflicts to resolve. Mentions with no item: \(check.archivedMentionCount) archived (\(check.archived.count) IDs), \(check.unresolvedMentionCount) unknown (\(check.unresolved.count) IDs).\n"
        for error in check.errors { text += "- ERROR: \(error)\n" }
        for warning in check.warnings { text += "- warning: \(warning)\n" }

        text += "\n## Retired IDs\n\n\(retired.files.count) IDs from \(retiredScan.files) archive files are in \(RetiredIDs.fileName): named by the archive and not defined in the plan. \(retiredScan.liveIDs) more IDs the archive names are live in the plan, so they are not retired.\n"
        for (name, files) in retiredScan.hardwareNames.sorted(by: { $0.key < $1.key }) {
            text += "- Left out as a hardware name, not an ID: \(name), in \(files.joined(separator: ", ")).\n"
        }

        text += "\n## Ambiguity register\n\n\(ambiguities.count) entries. Line numbers are source lines.\n\n"
        text += "| Category | Entries |\n|---|---|\n"
        for category in Ambiguity.Category.allCases {
            text += "| \(category.rawValue) | \(ambiguities.filter { $0.category == category }.count) |\n"
        }
        for category in Ambiguity.Category.allCases {
            let entries = ambiguities.filter { $0.category == category }
            guard !entries.isEmpty else { continue }
            text += "\n### \(category.rawValue) (\(entries.count))\n\n"
            for entry in entries.sorted(by: { ($0.line ?? 0) < ($1.line ?? 0) }) {
                let place = entry.line.map { "L\($0)" } ?? "?"
                text += "- \(place)\(entry.id.map { " \($0)" } ?? ""): \(entry.detail)\n"
            }
        }

        text += "\n## Mentions with no item\n\nArchived mentions name closed work in the retired list. Unknown ones are named nowhere. Some of those are not plan IDs at all: the plan reuses the same letter and number shape elsewhere (\"perf campaign S11\"), and a mention is a raw word, not a claim. Ranges written as \"R16.1 to R16.7\" give only their two ends.\n\n### Unknown (\(check.unresolved.count))\n\n"
        func list(_ counts: [String: Int]) -> String {
            counts.sorted(by: { ($0.value, $1.key) > ($1.value, $0.key) }).map { "- \($0.key): \($0.value) item\($0.value == 1 ? "" : "s")\n" }.joined()
        }
        text += list(check.unresolved)
        text += "\n### Archived (\(check.archived.count))\n\n" + list(check.archived)
        return text
    }
}
