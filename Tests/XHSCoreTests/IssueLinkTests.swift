import Foundation
import Testing
@testable import XHSCore

@Suite struct IssueLinkTests {
    @Test func aPaneKeepsItsItemAndPlanThroughReopen() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("issue-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("panes.json")
        let link = IssueLink(id: "S1.2", store: "/tmp/example plan")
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
            #expect(!other.args.joined().contains(link.id))
        }
        let tampered = #"[{"askFirst":true,"directory":"/tmp/example checkout","host":"","issue":{"id":"--bad","store":"relative"},"kind":"deshi","name":"worker","unrestricted":false}]"#
        try Data(tampered.utf8).write(to: file)
        #expect(try #require(SavedPanes.load(file).first).issue == nil)
    }

    @Test func suggestOnlyOneMatchingLocalCheckout() {
        let paths = ["/code/example", "/work/example", "/other"]
        #expect(IssueLink.suggest(repos: ["org/example"], recent: paths, isCheckout: { _ in true }) == nil)
        #expect(IssueLink.suggest(repos: ["org/example"], recent: paths, isCheckout: { $0 == paths[1] }) == paths[1])
        #expect(IssueLink.suggest(repos: [], recent: paths, isCheckout: { _ in true }) == nil)
        #expect(IssueLink.suggest(repos: ["other"], recent: paths, isCheckout: { _ in false }) == nil)
    }
}
