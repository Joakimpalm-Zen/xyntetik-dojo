import Foundation
import Testing
@testable import XHSCore

@Suite struct IssueLinkTests {
    @Test func aPaneKeepsItsItemAndPlanThroughReopen() throws {
        let folder = fixtureDirectory.appendingPathComponent("issue-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("panes.json")
        let link = IssueLink(id: "S1.2", store: "/tmp/example plan").assigned()
        let pane = SavedPane(kind: .deshi, host: "", directory: "/tmp/example checkout", name: "worker",
                             unrestricted: false, session: nil, mayRead: ["helper", "bad name"], issue: link)
        SavedPanes.save([pane], to: file)
        let restored = try #require(SavedPanes.load(file).first)
        #expect(restored.issue == link)
        #expect(restored.mayRead == ["helper"])
        let plan = Launcher.plan(kind: restored.kind, paneName: restored.name, host: nil, port: 1234,
                                 token: "example", runnerModel: nil, loginShell: "/bin/sh",
                                 directory: restored.directory, issue: restored.issue)
        #expect(plan.environment["BOCKA_STORE"] == link.store)
        #expect(plan.environment["BOCKA_ITEM"] == link.id)
        #expect(plan.environment["BOCKA_ACTOR"] == restored.name)
        let assignment = try #require(link.assignment)
        #expect(plan.environment["DOJO_ASSIGNMENT"] == assignment.uuidString.lowercased())
        #expect(!plan.args.joined().lowercased().contains(assignment.uuidString.lowercased()))
        #expect(plan.directory == restored.directory)
        #expect(plan.args.last?.contains("S1.2") == true)
        #expect(plan.args.last?.contains(link.store) == false)
        #expect(plan.args.last?.contains("--unattended") == false)
        for (kind, host) in [(HarnessKind.deshi, "remote"), (.codex, "")] {
            let unlinked = SavedPane(kind: kind, host: host, directory: "", name: "other",
                                     unrestricted: false, session: nil, issue: link)
            SavedPanes.save([unlinked], to: file)
            #expect(try #require(SavedPanes.load(file).first).issue == nil)
            let other = Launcher.plan(kind: kind, paneName: "other", host: host, port: 1234, token: "example",
                                      runnerModel: nil, loginShell: "/bin/sh", issue: link)
            #expect(other.environment["BOCKA_STORE"] == nil)
            #expect(other.environment["BOCKA_ITEM"] == nil)
            #expect(other.environment["DOJO_ASSIGNMENT"] == nil)
            #expect(!other.args.joined().contains(link.id))
        }
        let tampered = #"[{"askFirst":true,"directory":"/tmp/example checkout","host":"","issue":{"id":"--bad","store":"relative"},"kind":"deshi","name":"worker","unrestricted":false}]"#
        try Data(tampered.utf8).write(to: file)
        #expect(try #require(SavedPanes.load(file).first).issue == nil)
    }

    @Test func anotherPaneDoesNotInheritAnAssignment() {
        let base = ["DOJO_ASSIGNMENT": "old", "BOCKA_ACTOR": "old", "BOCKA_ITEM": "S1", "BOCKA_STORE": "/plan"]
        let clean = Launcher.paneEnvironment(from: base, adding: [:])
        #expect(clean["DOJO_ASSIGNMENT"] == nil)
        #expect(clean["BOCKA_ACTOR"] == nil && clean["BOCKA_ITEM"] == nil)
        #expect(clean["BOCKA_STORE"] == "/plan")
    }

    @Test func aDesktopOpenedByAToolStartsIndependentPanes() {
        let base = ["DOJO_DESHI_CHILD": "1", "BOCKA_ACTOR": "old", "BOCKA_ITEM": "S1", "BOCKA_STORE": "/plan"]
        let clean = Launcher.paneEnvironment(from: base, adding: [:])
        #expect(clean["DOJO_DESHI_CHILD"] == nil)
        #expect(clean["BOCKA_ACTOR"] == nil && clean["BOCKA_ITEM"] == nil)
        #expect(clean["BOCKA_STORE"] == "/plan")
        let linked = Launcher.paneEnvironment(from: base, adding: ["BOCKA_ITEM": "M2", "DOJO_ASSIGNMENT": "new"])
        #expect(linked["BOCKA_ITEM"] == "M2" && linked["DOJO_ASSIGNMENT"] == "new")
    }

    @Test func anEarlierLinkGetsOneAssignmentWhenOpened() throws {
        for json in [#"{"store":"/plan","id":"S1"}"#, #"{"store":"/plan","id":"S1","assignment":"bad"}"#] {
            let link = try JSONDecoder().decode(IssueLink.self, from: Data(json.utf8))
            #expect(link.assignment == nil)
            let first = link.assigned()
            #expect(first.assignment != nil)
            #expect(first.assigned() == first)
            #expect(first.assignment != link.assigned().assignment)
        }
    }

    @Test func startingTheSameTaskFindsItsOpenOrSavedWorkerOnlyInThatPlan() {
        let task = IssueLink(id: "S1", store: "/plan")
        let other = IssueLink(id: "S1", store: "/other")
        let saved = SavedPane(kind: .deshi, host: "", directory: "/work", name: "saved",
                              unrestricted: false, session: nil, issue: task)
        #expect(task.worker(open: [("running", task.assigned())], saved: [saved]) == .focus("running"))
        #expect(task.worker(open: [("other", other)], saved: [saved]) == .saved("saved"))
        #expect(other.worker(open: [("running", task)], saved: [saved]) == .new)
    }

    @Test func suggestOnlyOneMatchingLocalCheckout() {
        let paths = ["/code/example", "/work/example", "/other"]
        #expect(IssueLink.suggest(repos: ["org/example"], recent: paths, isCheckout: { _ in true }) == nil)
        #expect(IssueLink.suggest(repos: ["org/example"], recent: paths, isCheckout: { $0 == paths[1] }) == paths[1])
        #expect(IssueLink.suggest(repos: [], recent: paths, isCheckout: { _ in true }) == nil)
        #expect(IssueLink.suggest(repos: ["other"], recent: paths, isCheckout: { _ in false }) == nil)
    }
}
