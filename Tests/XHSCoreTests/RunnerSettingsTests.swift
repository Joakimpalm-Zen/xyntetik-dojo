import Foundation
import Testing
@testable import XHSCore

@Suite struct RunnerSettingsTests {
    private func view(_ data: String) throws -> [RunnerRoles.Group] {
        struct Snapshot: Decodable {
            let asked: RunnerSettings.Asked?
            let effective: RunnerSettings.Effective?
            let artifact: RunnerSettings.Artifact?
            let differences: [RunnerSettings.Difference]?
        }
        let info = try JSONDecoder().decode(Snapshot.self, from: Data(data.utf8))
        return RunnerSettings.rows("server", asked: info.asked, effective: info.effective,
                                   differences: info.differences ?? [], artifact: info.artifact,
                                   refresh: .init("Refresh", "settings"))
    }

    @Test func noLoadDoesNotShowOldDifferencesOrInventMeasurements() throws {
        let rows = try view(#"""
        {"asked":{"source":"override","context":"(private)"},"effective":null,
         "differences":[{"field":"context","reason":"old load","effective":123}]}
        """#)
        #expect(rows.first?.title.contains("Local override") == true)
        #expect(!rows.contains { $0.title.contains("old load") })
        let context = try #require(rows.first { $0.title == "Context" }?.comparison)
        #expect(context.requested == "(private)")
        #expect(context.loaded == "Not available")
    }

    @Test func hashingAndChangedFilesDoNotAdvertiseACompletedDigest() throws {
        let hash = String(repeating: "a", count: 64)
        for state in ["hashing", "changed_since_load", "unreadable", "unknown", "done"] {
            let rows = try view("""
                {"artifact":{"sha256_state":"\(state)","sha256":"\(hash)","check":"none"}}
                """)
            #expect(rows.contains { $0.title.contains(hash) } == (state == "done"))
            #expect(!rows.contains { $0.title.contains("verified") })
        }
    }

    @Test func aSignatureAndAReportedDigestAreDifferentChecks() throws {
        for (check, label) in [("signed", "Verified by Runner"), ("signature_unverified", "Not verified"),
                               ("none", "No check reported"), ("other", "Not available")] {
            let rows = try view("""
                {"asked":{"context":4096,"context_mode":"auto"},"effective":{"context":4096,"provenance":"done"},
                 "artifact":{"check":"\(check)","sha256_state":"hashing"}}
                """)
            #expect(rows.contains { $0.title == "Model signature · " + label })
            #expect(rows.first { $0.title == "Context" }?.comparison?.requested == "Auto (4096)")
        }
    }

    @Test func checkingTheDownloadIsNotASignatureCheck() throws {
        let rows = try view(#"{"artifact":{"check":"hub_sha256","sha256_state":"hashing"}}"#)
        #expect(rows.contains { $0.title == "Download · All files matched the Hub SHA-256 digests" })
        #expect(!rows.contains { $0.title.contains("Verified by Runner") })
    }

    @Test func pendingDeviceDetailsDoNotHideCapabilities() throws {
        let rows = try view(#"""
        {"effective":{"provenance":"pending","context":8192,"gpu_layers":null,
          "template":"example","sampling":{"temperature":0.0},"tool_protocol":"xml"}}
        """#)
        #expect(rows.contains { $0.title.contains("Waiting for device") })
        #expect(rows.contains { $0.title == "Tool protocol · xml" })
        #expect(rows.first { $0.title == "Context" }?.comparison?.loaded == "8192")
        #expect(rows.first { $0.title == "GPU" }?.comparison?.loaded == "Not available")
    }
}
