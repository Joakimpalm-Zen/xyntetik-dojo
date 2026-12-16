import BockaCore
import Foundation

/// The CLI's versioned read contract, separate from on-disk bytes and app models.
func emitJSON(_ command: String, _ fields: [String: Any]) {
    var value = fields
    value["schema_version"] = 1
    value["command"] = command
    do {
        var data = try JSONText.data(value)
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    } catch {
        fail("cannot encode JSON: \(error)")
    }
}

func readinessJSON(_ r: Readiness) -> [String: Any] {
    var data: [String: Any] = ["state": r.state.rawValue, "reason": r.reason,
                               "targets": r.targets, "from_marker": r.fromMarker]
    data["source"] = r.source
    return data
}

func itemJSON(_ item: Item, in store: Store) -> [String: Any] {
    var d: [String: Any] = ["id": item.id, "title": item.title, "kind": item.kind.rawValue,
        "project": item.project, "rank": item.rank, "status": item.status.rawValue,
        "reviewed": item.reviewed, "body": item.body, "markers": item.markers,
        "mentions": item.mentions, "blocked_by": item.blockedBy, "same_as": item.sameAs,
        "related": item.related, "runs_on": item.runsOn, "repos": item.repos, "evidence": item.evidence,
        "owner_options": item.ownerOptions.map { option -> [String: Any] in
            var o: [String: Any] = ["label": option.label]; o["why"] = option.why; return o
        }, "readiness": readinessJSON(store.readiness(of: item)),
        "open_mentions": store.openMentions(of: item), "blocks": store.blocks(item.id),
        "unblocks_count": store.unblocks(item.id).count]
    d["parent"] = item.parent; d["size"] = item.size; d["status_note"] = item.statusNote
    d["closed"] = item.closed; d["hold"] = item.hold
    d["owner_decision"] = item.ownerDecision; d["owner_action"] = item.ownerAction
    d["owner_discuss"] = item.ownerDiscuss; d["owner_problem"] = item.ownerProblem
    d["claimed_by"] = item.claimedBy; d["claimed"] = item.claimed
    // The stored place, and the place counting from 1 in the queue as it stands
    d["priority"] = item.priority; d["queue_position"] = store.queuePosition(of: item.id)
    d["defined_in"] = item.definedIn; d["conflicts_with"] = item.conflictsWith
    d["source_commit"] = item.sourceCommit; d["source_sha256"] = item.sourceSHA256
    if let lines = item.sourceLines { d["source_lines"] = ["start": lines.start, "end": lines.end] }
    // Each picture with its caption and its path in the plan folder
    d["pictures"] = item.pictures.map { line -> [String: Any] in
        var p: [String: Any] = ["caption": line.caption, "file": line.file]
        p["path"] = store.picturePath(line)
        return p
    }
    return d
}

func noteJSON(_ note: Note) -> [String: Any] {
    var d: [String: Any] = ["name": note.name, "number": note.number, "title": note.title, "body": note.body]
    d["source_commit"] = note.sourceCommit; d["source_sha256"] = note.sourceSHA256
    if let lines = note.sourceLines { d["source_lines"] = ["start": lines.start, "end": lines.end] }
    return d
}
