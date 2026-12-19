import BockaCore
import Foundation

extension IssueLink {
    /// A snapshot for the owner. Plan text is never a command, a link to follow or
    /// proof that a check passed. Keep each field on its own labeled line.
    func reviewText(_ answer: LinkedItemLookup, tokens: [String]) -> String {
        func display(_ value: String) -> String {
            // Omit oversized values whole. Truncating a credential before redacting
            // could leave a recognizable prefix on screen.
            guard value.utf8.count <= 4096 else { return "(long field omitted)" }
            let safe = Redact.apply(value, tokens: tokens).text
            let flat = safe.components(separatedBy: DeshiActivity.unsafeText.union(.newlines)).joined(separator: " ")
            guard flat.utf8.count > 512 else { return flat }
            var budget = 509
            return String(flat.prefix { character in
                budget -= character.utf8.count
                return budget >= 0
            }) + "…"
        }
        let label = "Bocka " + display(id)
        let location = store.hasPrefix("ssh://") ? "local copy" : "plan"
        let unavailable = "\(label) is unavailable. Open its original plan in Bocka."
        switch answer {
        case .unavailable: return unavailable
        case .retired: return "\(label) is archived in the \(location)."
        case .missing: return "\(label) is missing from the \(location)."
        case .item(let item, let source):
            guard item.id == id else { return unavailable }
            var lines = ["\(label)  ·  \(item.status.rawValue)  ·  \(display(item.title))"]
            if case .copy(let date, let away) = source {
                lines.append("Local copy" + (date.map { " as of " + display($0) } ?? "")
                             + (away == true ? "  ·  host offline" : ""))
            }
            func add(_ key: String, _ value: String?) {
                if let value, !value.isEmpty { lines.append(key + "  " + display(value)) }
            }
            if let claim = item.claim {
                lines.append("Claimed by " + display(claim.by) + (claim.on.map { " on " + display($0) } ?? ""))
            }
            add("Closed", item.closed)
            add("Note", item.statusNote)
            add("Hold", item.hold)
            if let question = item.question {
                add("Decision", question.decision)
                for option in question.options.prefix(10) {
                    lines.append("  • " + display(option.label) + (option.why.map { " (" + display($0) + ")" } ?? ""))
                }
                if question.options.count > 10 { lines.append("More options in Bocka.") }
                add("Discuss", question.discuss)
                add("Action", question.action)
                add("Problem", question.problem)
            }
            if !item.evidence.isEmpty {
                lines.append("Evidence given  " + item.evidence.prefix(12).map(display).joined(separator: ", "))
                if item.evidence.count > 12 { lines.append("More evidence in Bocka.") }
            } else if item.status == .done {
                lines.append("No evidence recorded.")
            }
            return lines.joined(separator: "\n")
        }
    }
}
