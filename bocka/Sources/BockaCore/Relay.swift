import Foundation

/// What a pane on another host may ask of the plan, through Dojo's relay. See `RelayPolicy`.
public enum RelayRequest: Equatable, Sendable {
    case claim(String)
    case release(String)
    case show(String)
    case ready
    case active
    /// What others changed since this pane last looked.
    case changes
    /// A remote agent's done carries its evidence too.
    case status(String, ItemStatus, note: String?, evidence: [String]? = nil)
    case addition(String, String)
}

/// The only gate on the words of a relayed request, so anything it does not name is refused. A relayed
/// message is never the owner's approval: nothing here sets an owner field, a hold or a review, and
/// `Mutator.relayed` keeps status changes off what waits on the owner, under the write lock.
///
/// The words stay data. They become a `RelayRequest` and never reach a command line, so a value that
/// looks like a flag is only text, and a word that is a flag is refused where a word has a fixed meaning.
public enum RelayPolicy {
    /// The name in the change log, from Dojo and never from the words.
    public static func pane(_ name: String?) throws -> String {
        guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MutationError.refused("no RELAY_PANE: this program runs from Dojo's relay")
        }
        try oneLine(name, "the pane name")
        // Actor.app is who the log and the overview take for the owner.
        if name.trimmingCharacters(in: .whitespaces).lowercased() == Actor.app {
            throw MutationError.refused("a pane named \(name) cannot write to the plan: that name is the owner's")
        }
        return name
    }

    public static func request(_ words: [String]) throws -> RelayRequest {
        for word in words { try oneLine(word, "a word") }
        guard let verb = words.first else { throw MutationError.refused(usage) }
        let rest = Array(words.dropFirst())
        switch verb {
        case "ready", "active", "changes":
            guard rest.isEmpty else { throw MutationError.refused("\(verb) takes nothing here") }
            return verb == "ready" ? .ready : verb == "active" ? .active : .changes
        case "claim", "release", "show":
            guard rest.count == 1 else { throw MutationError.refused("\(verb) takes one item ID") }
            let id = try itemID(rest[0])
            return verb == "claim" ? .claim(id) : verb == "release" ? .release(id) : .show(id)
        case "set":
            guard rest.count >= 2 else { throw MutationError.refused("set takes an item ID and what to set") }
            return try set(itemID(rest[0]), rest.dropFirst())
        default:
            throw MutationError.refused(usage)
        }
    }

    /// A relayed text reads as what it is, wherever the plan shows it without the log.
    public static func attributed(_ text: String, pane: String) -> String {
        "Relayed from \(pane): \(text)"
    }

    private static let usage = "the relay takes: claim <ID>, release <ID>, show <ID>, ready, active, changes, "
        + "set <ID> status=<status> [note=...] [evidence=...], set <ID> body+=..."

    private static func set(_ id: String, _ pairs: ArraySlice<String>) throws -> RelayRequest {
        var fields: [String: String] = [:]
        for pair in pairs {
            guard let equals = pair.firstIndex(of: "=") else { throw MutationError.refused("not key=value: \(pair)") }
            let key = String(pair[..<equals])
            guard ["status", "note", "evidence", "body+"].contains(key) else { throw MutationError.refused("the relay cannot set \(key)") }
            guard fields[key] == nil else { throw MutationError.refused("\(key) is given twice") }
            fields[key] = String(pair[pair.index(after: equals)...])
        }
        if let text = fields["body+"] {
            guard fields.count == 1 else { throw MutationError.refused("set body+= on its own") }
            return .addition(id, text)
        }
        guard let word = fields["status"] else { throw MutationError.refused("a note goes with a status") }
        guard let status = ItemStatus(rawValue: word) else { throw MutationError.refused("bad status \(word)") }
        let evidence = fields["evidence"].map { $0.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } }
        return .status(id, status, note: fields["note"], evidence: evidence)
    }

    private static func itemID(_ word: String) throws -> String {
        guard word.range(of: #"^[A-Z]{1,3}[0-9]+[a-z]?(\.[0-9]+[a-z]?)*$"#, options: .regularExpression) != nil else {
            throw MutationError.refused("not an item ID: \(word)")
        }
        return word
    }

    /// A line break would let one word read as two lines of a file, and no word here needs a control.
    private static func oneLine(_ text: String, _ what: String) throws {
        let breaks = text.unicodeScalars.contains {
            [.control, .lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
        }
        if breaks { throw MutationError.refused("\(what) must be one line, with no control characters") }
    }
}
