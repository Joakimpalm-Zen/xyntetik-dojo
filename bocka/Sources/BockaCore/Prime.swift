import Foundation

/// `bocka prime --as <name>`, the brief an agent's session starts with. Its own claims (and
/// whether each can go on), the next ready items it may take, and Bocka's rules for working an item,
/// with its name filled in so each line can be run as it is. Short enough for a session-start hook:
/// a fixed number of rows, never the whole plan (prior art: `bd prime`).
public enum Prime {
    /// Rows of claims shown before the rest is counted: a hook's output should stay one screen.
    public static let claimRows = 10

    /// The name a store gives when nobody said who is asking (Actor.resolve's last resort).
    public static let anonymous = "cli"

    /// Rows of changes shown before the rest is counted.
    public static let changeRows = 10

    /// `changes` is what others changed since this agent last looked (ChangeCursor.look), and the time
    /// that look started from, so the rows past the first few can be listed again.
    public static func brief(_ store: Store, name: String, limit: Int = 5, today: String? = nil,
                             changes: (rows: [ChangeRow], from: String)? = nil) -> String {
        var lines = ["bocka prime: \(name), plan \"\(store.name)\""]
        guard name != anonymous, !name.isEmpty else {
            lines.append("Who is asking? Give --as <name> (or set BOCKA_ACTOR); the brief is per agent.")
            return lines.joined(separator: "\n")
        }
        // First, so a session-start hook shows it without being asked. Nothing when nothing changed.
        if let changes, !changes.rows.isEmpty {
            let rows = Changes.ownerFirst(changes.rows)
            let owner = rows.filter(\.byOwner).count
            lines.append("Since you last looked (\(rows.count)\(owner > 0 ? ", the owner's first, starred" : "")):")
            for row in rows.prefix(changeRows) { lines.append("  " + cut(row.line, 118)) }
            if rows.count > changeRows {
                lines.append("  (\(rows.count - changeRows) more: bocka changes --as \(name) --since \(changes.from))")
            }
        }
        let claims = store.claims().filter { $0.claimedBy == name }
        lines.append("Claimed by you (\(claims.count)):")
        if claims.isEmpty { lines.append("  nothing: take one from below") }
        for item in claims.prefix(claimRows) {
            let readiness = store.readiness(of: item)
            let stuck = readiness.state == .inProgress ? "" : "  NOT WORKABLE: \(cut(readiness.reason, 90))"
            lines.append("  " + row(item) + "  since \(item.claimed ?? "?")" + stuck)
        }
        if claims.count > claimRows { lines.append("  (\(claims.count - claimRows) more: bocka active)") }

        // The owner's priority queue first, whole and in order, each item with its state; nothing
        // when the queue is empty
        let queue = store.priorityQueue()
        if !queue.isEmpty {
            lines.append("Priority queue (\(queue.count)):")
            for (n, item) in queue.prefix(limit).enumerated() {
                lines.append("  \(n + 1)  " + row(item) + "  " + cut(store.readiness(of: item).stateLine, 90))
            }
            if queue.count > limit { lines.append("  (\(queue.count - limit) more: bocka prio)") }
        }

        // the queue's ready items lead, marked with their place
        let ready = store.readyList(runsOn: name).pickOrder
        lines.append("Ready for you (\(min(limit, ready.count)) of \(ready.count)):")
        if ready.isEmpty { lines.append("  nothing reviewed is ready") }
        for entry in ready.prefix(limit) {
            lines.append("  " + row(entry.item) + (store.queuePosition(of: entry.id).map { "  priority \($0)" } ?? ""))
        }

        // What came back or expired, counted, for whoever picks it up
        if let today {
            let due = store.due(today: today)
            if !due.isEmpty { lines.append("Due: \(due.count) (bocka due): held items whose wake date came, or expired verifications") }
        }
        lines.append("Rules:")
        lines += rules(name).map { "  - " + $0 }
        return lines.joined(separator: "\n")
    }

    /// Bocka's own rules for working an item, as commands this agent can run. Store-specific doctrine
    /// lives in the store's notes (`bocka notes`), not here.
    public static func rules(_ name: String) -> [String] {
        [
            "Take the first ready item of the priority queue before anything else from Ready: bocka ready --claim --as \(name) does. The queue is an order, not a lock: any ready item can still be claimed.",
            "Hold an item before working it: bocka claim ID --as \(name). Claim again to renew: past its ttl (4h unless --ttl) a claim is flagged as not renewed, never released by itself.",
            "Write what you found and did into the item: bocka set ID body+=\"...\" --as \(name).",
            "A status change carries its note: bocka set ID status=partial note=\"...\" --as \(name).",
            "A done carries its proof: bocka set ID status=done evidence=pr:<n> (or commit:<sha>, test:<target>, file:<path>, or none with note=\"why\") --as \(name).",
            "A question for the owner never waits on the answer: bocka set ID owner_decision=\"...\" owner_options=\"Recommended :: why | Other\" --as \(name), then go on.",
            "New work gets its ID from Bocka, never typed: bocka new --parent ID --title \"...\" --as \(name).",
            "What others changed since you last looked: bocka changes --as \(name).",
            "Stopping: bocka release ID --as \(name).",
        ]
    }

    private static func row(_ item: Item) -> String {
        "\(item.id)  \(item.size ?? "-")  \(cut(item.title, 72))"
    }

    /// One line stays one line: a long title or reason ends in an ellipsis (`bocka show ID` has it all).
    static func cut(_ text: String, _ width: Int) -> String {
        let flat = text.replacingOccurrences(of: "\n", with: " ")
        return flat.count > width ? String(flat.prefix(width - 1)) + "\u{2026}" : flat
    }
}
