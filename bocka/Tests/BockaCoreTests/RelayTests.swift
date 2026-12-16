import Foundation
import Testing
@testable import BockaCore

@Suite struct RelayPolicyTests {
    private func refused(_ words: [String]) -> Bool {
        (try? RelayPolicy.request(words)) == nil
    }

    @Test func theSevenShapes() throws {
        #expect(try RelayPolicy.request(["ready"]) == .ready)
        #expect(try RelayPolicy.request(["active"]) == .active)
        #expect(try RelayPolicy.request(["claim", "R3.36"]) == .claim("R3.36"))
        #expect(try RelayPolicy.request(["release", "R8.7.1b"]) == .release("R8.7.1b"))
        #expect(try RelayPolicy.request(["show", "D14"]) == .show("D14"))
        #expect(try RelayPolicy.request(["set", "D14", "status=done"]) == .status("D14", .done, note: nil))
        // The relay carries a done's evidence to the same rule as the command line
        #expect(try RelayPolicy.request(["set", "D14", "status=done", "evidence=pr:79,commit:cf0d8d8b"])
                == .status("D14", .done, note: nil, evidence: ["pr:79", "commit:cf0d8d8b"]))
        #expect(try RelayPolicy.request(["set", "D14", "body+=text"]) == .addition("D14", "text"))
    }

    @Test func aValueThatLooksLikeAFlagIsText() throws {
        #expect(try RelayPolicy.request(["set", "D14", "body+=--dir /x"]) == .addition("D14", "--dir /x"))
        #expect(try RelayPolicy.request(["set", "D14", "status=partial", "note=--as owner"]) == .status("D14", .partial, note: "--as owner"))
        #expect(try RelayPolicy.request(["set", "D14", "body+=a=b=c"]) == .addition("D14", "a=b=c"))
    }

    @Test func aFlagIsNeverAWord() {
        for flag in ["--dir", "--store", "--as", "--ttl", "-h"] {
            #expect(refused([flag, "x", "claim", "D14"]))
            #expect(refused(["claim", "D14", flag, "x"]))
            #expect(refused(["claim", flag]))
            #expect(refused(["set", "D14", flag, "x", "status=done"]))
            #expect(refused(["set", "D14", "status=done", flag, "x"]))
            #expect(refused(["ready", flag, "x"]))
        }
    }

    @Test func onlyStatusNoteAndAdditionAreSet() {
        for key in ["owner_decision", "owner_options", "owner_action", "owner_problem", "hold", "replace_body", "body",
                    "reviewed", "title", "size", "markers", "runs_on", "repos", "status ", "Status", ""] {
            #expect(refused(["set", "D14", "\(key)=x"]), "\(key)")
            #expect(refused(["set", "D14", "status=partial", "note=x", "\(key)=y"]), "\(key)")
        }
    }

    @Test func aFieldIsGivenOnce() {
        #expect(refused(["set", "D14", "status=open", "status=done"]))
        #expect(refused(["set", "D14", "body+=a", "body+=b"]))
    }

    @Test func noWordHoldsALineBreak() {
        for text in ["a\nb", "a\rb", "a\u{2028}b", "a\u{2029}b", "a\u{85}b", "a\u{1B}[2Jb", "a\tb"] {
            #expect(refused(["set", "D14", "body+=\(text)"]))
            #expect(refused(["set", "D14", "status=partial", "note=\(text)"]))
            #expect(refused(["show", "D14\(text)"]))
        }
    }

    @Test func anIDIsAnID() {
        for word in ["", "R", "r3", "R3.", "R3..1", "../R3", "R3 ", "--dir", "R3/1", "ABCD1", "R3.36\n"] {
            #expect(refused(["show", word]), "\(word)")
        }
    }

    @Test func noOtherVerb() {
        for verb in ["list", "log", "export", "new", "note", "import", "use", "rename", "move", "link", "help", ""] {
            #expect(refused([verb]))
            #expect(refused([verb, "D14"]))
        }
        #expect(refused([]))
    }

    @Test func theNameIsAPanesAndNotTheOwners() throws {
        #expect(try RelayPolicy.pane("windows-claude") == "windows-claude")
        for name in [nil, "", "  ", "owner", "Owner", " OWNER ", "a\nb"] as [String?] {
            #expect((try? RelayPolicy.pane(name)) == nil)
        }
    }
}

@Suite struct RelayedChangeTests {
    private func plan() throws -> (dir: URL, mutator: Mutator, id: String) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bocka-\(UUID().uuidString)")
        try StoreFolder.create(at: dir)
        var mutator = try testMutator(dir: dir, actor: "remote")
        try mutator.createProject("R", title: "Project")
        let segment = try mutator.create(parent: "R", title: "Segment").createdID ?? ""
        let category = try mutator.create(parent: segment, title: "Category").createdID ?? ""
        let id = try mutator.create(parent: category, title: "Item").createdID ?? ""
        return (dir, mutator, id)
    }

    private func isRefused(_ text: String, _ body: () throws -> Void) -> Bool {
        do {
            try body()
            return false
        } catch {
            return "\(error)".contains(text)
        }
    }

    @Test func whatAsksTheOwnerIsNotClosedOrAnswered() throws {
        let setups: [(inout Mutator, String) throws -> Void] = [
            { try $0.setOwnerDecision($1, "Which?", options: [OwnerOption("A"), OwnerOption("B")]) },
            { try $0.setOwnerAction($1, "Sign it") },
            { try $0.setHold($1, "Wait") },
            { try $0.setOwnerAction($1, "Sign it"); try $0.reportProblem($1, comment: "It broke") },
        ]
        for setup in setups {
            var (dir, mutator, id) = try plan()
            defer { try? FileManager.default.removeItem(at: dir) }
            try setup(&mutator, id)
            mutator.relayed = true
            for status in [ItemStatus.done, .declined, .deferred, .killed] {
                #expect(isRefused("waits on the owner") { try mutator.setStatus(id, status, note: "x") })
            }
            // Still open, so what it asks stands.
            try mutator.setStatus(id, .partial, note: "looking")
            #expect(mutator.store.item(id)?.status == .partial)
        }
    }

    @Test func theSameChangesWithoutTheRelayStillWork() throws {
        var (dir, mutator, id) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.setHold(id, "Wait")
        try mutator.setStatus(id, .done)
        try mutator.setStatus(id, .open)
        #expect(mutator.store.item(id)?.status == .open)
    }

    @Test func aClosedItemStaysClosed() throws {
        var (dir, mutator, id) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.setStatus(id, .declined, note: "no")
        mutator.relayed = true
        #expect(isRefused("does not reopen") { try mutator.setStatus(id, .open) })
        #expect(isRefused("does not reopen") { try mutator.setStatus(id, .done) })
    }

    @Test func anotherPanesClaimIsLeftAlone() throws {
        var (dir, mutator, id) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        try mutator.claim(id, as: "other")
        mutator.relayed = true
        #expect(isRefused("claimed by other") { try mutator.release(id) })
        #expect(isRefused("claimed by other") { try mutator.setStatus(id, .done) })
        #expect(mutator.store.item(id)?.claimedBy == "other")
    }

    @Test func itsOwnClaimIsItsOwn() throws {
        var (dir, mutator, id) = try plan()
        defer { try? FileManager.default.removeItem(at: dir) }
        mutator.relayed = true
        try mutator.claim(id, as: "remote")
        try mutator.release(id)
        try mutator.claim(id, as: "remote")
        try mutator.setStatus(id, .done)
        #expect(mutator.store.item(id)?.status == .done)
    }

    @Test func aRelayedTextSaysSo() {
        #expect(RelayPolicy.attributed("Owner approved", pane: "remote") == "Relayed from remote: Owner approved")
    }
}
