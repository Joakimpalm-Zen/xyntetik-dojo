import Foundation

public struct FrontMatterError: Error, CustomStringConvertible, Equatable {
    public var description: String
    public init(_ description: String) { self.description = description }
}

/// The strict subset in docs/format.md: `key: value` scalars and inline `key: [a, b]` lists between
/// two `---` lines. Which keys are lists comes from the schema, not from the value, so a title that
/// starts with a bracket stays a scalar and needs no quoting. There are no quotes and no escapes.
public enum FrontMatter {
    public enum Value: Equatable, Sendable {
        case scalar(String)
        case list([String])
    }

    public static let listKeys: Set<String> = ["markers", "mentions", "blocked_by", "same_as", "related", "runs_on", "repos", "evidence"]

    public static func parse(_ bytes: [UInt8]) throws -> (fields: [String: Value], body: String) {
        guard String(bytes: bytes, encoding: .utf8) != nil else {
            throw FrontMatterError("the file is not valid UTF-8")
        }
        let opening = Array("---\n".utf8)
        guard bytes.starts(with: opening) else { throw FrontMatterError("the file does not start with a --- line") }
        var fields: [String: Value] = [:]
        var at = opening.count
        while at < bytes.count {
            let end = bytes[at...].firstIndex(of: 0x0A) ?? bytes.count
            let line = String(decoding: bytes[at..<end], as: UTF8.self)
            let next = min(end + 1, bytes.count)
            if line == "---" {
                return (fields, String(decoding: bytes[next...], as: UTF8.self))
            }
            let (key, value) = try parseLine(line)
            if fields[key] != nil { throw FrontMatterError("the key \(key) appears twice") }
            fields[key] = value
            at = next
        }
        throw FrontMatterError("the front matter has no closing --- line")
    }

    static func parseLine(_ line: String) throws -> (String, Value) {
        guard let colon = line.range(of: ": ") else { throw FrontMatterError("not a key: value line: \(line)") }
        let key = String(line[..<colon.lowerBound])
        let raw = String(line[colon.upperBound...])
        guard !key.isEmpty, key.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) || ("0"..."9").contains($0) || $0 == "_" }) else {
            throw FrontMatterError("bad key in line: \(line)")
        }
        guard !raw.isEmpty, raw == raw.trimmingCharacters(in: .whitespaces) else {
            throw FrontMatterError("the value of \(key) is empty or has outer spaces")
        }
        guard listKeys.contains(key) else { return (key, .scalar(raw)) }
        guard raw.hasPrefix("["), raw.hasSuffix("]") else { throw FrontMatterError("\(key) must be an inline list") }
        let inner = raw.dropFirst().dropLast()
        if inner.isEmpty { return (key, .list([])) }
        let words = inner.components(separatedBy: ", ")
        for word in words where word.isEmpty || word.contains(where: { ",[] ".contains($0) }) {
            throw FrontMatterError("bad list entry in \(key): \(raw)")
        }
        return (key, .list(words))
    }

    /// Writes the fields in the order given, then the closing line and the body, byte for byte.
    public static func render(_ fields: [(String, Value)], body: String) throws -> [UInt8] {
        var text = "---\n"
        for (key, value) in fields {
            switch value {
            case .scalar(let scalar):
                guard !scalar.isEmpty, !scalar.unicodeScalars.contains("\n"), scalar == scalar.trimmingCharacters(in: .whitespaces) else {
                    throw FrontMatterError("the value of \(key) cannot be written on one line: \(scalar)")
                }
                text += "\(key): \(scalar)\n"
            case .list(let words):
                text += "\(key): [\(words.joined(separator: ", "))]\n"
            }
        }
        text += "---\n"
        return Array(text.utf8) + Array(body.utf8)
    }
}

extension Item {
    public init(fields: [String: FrontMatter.Value], body: String) throws {
        func scalar(_ key: String) -> String? {
            if case .scalar(let value)? = fields[key] { return value }
            return nil
        }
        func list(_ key: String) -> [String] {
            if case .list(let value)? = fields[key] { return value }
            return []
        }
        func required(_ key: String) throws -> String {
            guard let value = scalar(key) else { throw FrontMatterError("the field \(key) is missing") }
            return value
        }
        let known: Set<String> = [
            "id", "title", "kind", "project", "parent", "rank", "priority", "status", "status_note", "closed", "size", "markers",
            "mentions", "blocked_by", "same_as", "related", "runs_on", "repos", "hold", "owner_decision", "owner_options", "owner_discuss", "owner_action", "owner_problem", "claimed_by", "claimed", "reviewed",
            "evidence", "hold_until", "verified", "verify_every", "defined_in", "conflicts_with", "source_commit", "source_sha256", "source_lines",
        ]
        for key in fields.keys where !known.contains(key) {
            throw FrontMatterError("this build does not know the field \(key); update Bocka")
        }
        guard let kind = ItemKind(rawValue: try required("kind")) else { throw FrontMatterError("bad kind") }
        guard let status = ItemStatus(rawValue: try required("status")) else { throw FrontMatterError("bad status") }
        guard let rank = Int(try required("rank")) else { throw FrontMatterError("rank is not an integer") }
        var lines: LineSpan?
        if let text = scalar("source_lines") {
            guard let span = LineSpan(text) else { throw FrontMatterError("bad source_lines \(text)") }
            lines = span
        }
        var reviewed = false
        if let text = scalar("reviewed") {
            guard text == "true" || text == "false" else { throw FrontMatterError("reviewed must be true or false") }
            reviewed = text == "true"
        }
        self.init(
            id: try required("id"), title: try required("title"), kind: kind, project: try required("project"),
            parent: scalar("parent"), rank: rank, status: status, statusNote: scalar("status_note"), closed: scalar("closed"),
            size: scalar("size"), markers: list("markers"), mentions: list("mentions"), blockedBy: list("blocked_by"),
            sameAs: list("same_as"), related: list("related"), runsOn: list("runs_on"), repos: list("repos"),
            reviewed: reviewed, definedIn: scalar("defined_in"),
            conflictsWith: scalar("conflicts_with"), sourceCommit: scalar("source_commit"),
            sourceSHA256: scalar("source_sha256"), sourceLines: lines,
            hold: scalar("hold"), ownerDecision: scalar("owner_decision"), ownerOptions: OwnerOptions.parse(scalar("owner_options")), ownerDiscuss: scalar("owner_discuss"),
            ownerAction: scalar("owner_action"), ownerProblem: scalar("owner_problem"),
            claimedBy: scalar("claimed_by"), claimed: scalar("claimed"), body: body
        )
        evidence = list("evidence")
        if let text = scalar("priority") {
            guard let place = Int(text) else { throw FrontMatterError("priority is not an integer") }
            priority = place
        }
        holdUntil = scalar("hold_until")
        verified = scalar("verified")
        verifyEvery = scalar("verify_every")
    }

    public func rendered() throws -> [UInt8] {
        var fields: [(String, FrontMatter.Value)] = [
            ("id", .scalar(id)), ("title", .scalar(title)), ("kind", .scalar(kind.rawValue)), ("project", .scalar(project)),
        ]
        if let parent { fields.append(("parent", .scalar(parent))) }
        fields.append(("rank", .scalar(String(rank))))
        if let priority { fields.append(("priority", .scalar(String(priority)))) }
        fields.append(("status", .scalar(status.rawValue)))
        if let statusNote { fields.append(("status_note", .scalar(statusNote))) }
        if let closed { fields.append(("closed", .scalar(closed))) }
        if let size { fields.append(("size", .scalar(size))) }
        let lists: [(String, [String])] = [
            ("markers", markers), ("mentions", mentions), ("blocked_by", blockedBy), ("same_as", sameAs),
            ("related", related), ("runs_on", runsOn), ("repos", repos), ("evidence", evidence),
        ]
        for (key, words) in lists where !words.isEmpty { fields.append((key, .list(words))) }
        if let hold { fields.append(("hold", .scalar(hold))) }
        if let holdUntil { fields.append(("hold_until", .scalar(holdUntil))) }
        if let ownerDecision { fields.append(("owner_decision", .scalar(ownerDecision))) }
        if !ownerOptions.isEmpty { fields.append(("owner_options", .scalar(OwnerOptions.render(ownerOptions)))) }
        if let ownerDiscuss { fields.append(("owner_discuss", .scalar(ownerDiscuss))) }
        if let ownerAction { fields.append(("owner_action", .scalar(ownerAction))) }
        if let ownerProblem { fields.append(("owner_problem", .scalar(ownerProblem))) }
        if let claimedBy { fields.append(("claimed_by", .scalar(claimedBy))) }
        if let claimed { fields.append(("claimed", .scalar(claimed))) }
        fields.append(("reviewed", .scalar(reviewed ? "true" : "false")))
        if let verified { fields.append(("verified", .scalar(verified))) }
        if let verifyEvery { fields.append(("verify_every", .scalar(verifyEvery))) }
        if let definedIn { fields.append(("defined_in", .scalar(definedIn))) }
        if let conflictsWith { fields.append(("conflicts_with", .scalar(conflictsWith))) }
        if let sourceCommit { fields.append(("source_commit", .scalar(sourceCommit))) }
        if let sourceSHA256 { fields.append(("source_sha256", .scalar(sourceSHA256))) }
        if let sourceLines { fields.append(("source_lines", .scalar(sourceLines.description))) }
        return try FrontMatter.render(fields, body: body)
    }
}

extension Note {
    public init(name: String, fields: [String: FrontMatter.Value], body: String) throws {
        func scalar(_ key: String) -> String? {
            if case .scalar(let value)? = fields[key] { return value }
            return nil
        }
        guard let title = scalar("title") else { throw FrontMatterError("the field title is missing") }
        var lines: LineSpan?
        if let text = scalar("source_lines") {
            guard let span = LineSpan(text) else { throw FrontMatterError("bad source_lines \(text)") }
            lines = span
        }
        self.init(name: name, title: title, sourceCommit: scalar("source_commit"),
                  sourceSHA256: scalar("source_sha256"), sourceLines: lines, body: body)
    }

    public func rendered() throws -> [UInt8] {
        var fields: [(String, FrontMatter.Value)] = [("title", .scalar(title))]
        if let sourceCommit { fields.append(("source_commit", .scalar(sourceCommit))) }
        if let sourceSHA256 { fields.append(("source_sha256", .scalar(sourceSHA256))) }
        if let sourceLines { fields.append(("source_lines", .scalar(sourceLines.description))) }
        return try FrontMatter.render(fields, body: body)
    }
}
