import Foundation

/// The request carried by a download button is the exact selection the owner saw.
/// A profile fit uses an integer revision. Only a Hub fit has a model and a commit.
struct RunnerDownload: Codable, Equatable, Sendable {
    let model: String
    let revision: String
    let files: [String]

    struct Selection: Decodable {
        let model, revision, kv: String?
        let files: [String]?
        enum Keys: CodingKey { case model, revision, files, kv }

        init(from decoder: Decoder) throws {
            let item = try decoder.container(keyedBy: Keys.self)
            kv = try item.decodeIfPresent(String.self, forKey: .kv)
            model = try item.decodeIfPresent(String.self, forKey: .model)
            revision = model == nil ? nil : try item.decodeIfPresent(String.self, forKey: .revision)
            files = try item.decodeIfPresent([String].self, forKey: .files)
        }

        func accepted(for name: String) -> RunnerDownload? {
            guard let model, model == name, let revision, revision.utf8.count == 40,
                  revision.allSatisfy(\.isHexDigit), let files, !files.isEmpty,
                  files.allSatisfy({ !$0.isEmpty }), Set(files).count == files.count else { return nil }
            return RunnerDownload(model: model, revision: revision, files: files)
        }
    }

    func rows(answer: String, diskShort: Bool?, confirming: Bool = false) -> [RunnerRoles.Group] {
        let risky = ["does_not_fit", "will_not_load"].contains(answer) || diskShort == true
        let question = risky && !confirming
        let warning: String
        if confirming {
            warning = "This model may not load or may exceed free disk space. Download anyway?"
        } else if risky {
            warning = "Review the fit and disk warnings before downloading."
        } else if answer == "pages" {
            warning = "Runner expects paging. Downloading may still be useful on another machine."
        } else if !["fits", "fits_with_kv", "partial_gpu"].contains(answer) {
            warning = "Fit is uncertain. Check the missing information before downloading."
        } else {
            warning = "Downloads to the local cache. No model will start."
        }
        let label = question ? "Review download" : (confirming ? "Download anyway" : "Download model")
        var actions = [RunnerRoles.Control(label, question ? "reviewPull" : "model.pull", download: self)]
        if confirming { actions.append(.init("Cancel", "cancelEdit")) }
        var rows = [RunnerRoles.Group(RunnerControl.shown(model) + " · revision " + revision)]
        rows += files.map { RunnerRoles.Group(RunnerControl.shown($0)) }
        rows.append(.init(warning, actions))
        return rows
    }

    struct Receipt: Decodable {
        let check, path, revision: String?
        func row() -> RunnerRoles.Group {
            guard check == "sha256", let revision, revision.utf8.count == 40, revision.allSatisfy(\.isHexDigit) else {
                return .init("Unverified download · no matching digest for every file. Check the files before use.")
            }
            var actions: [RunnerRoles.Control] = []
            if let path, path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil {
                actions.append(.init("New profile", "newProfile", ["path": path]))
            }
            return .init("SHA-256 matched at download · revision " + revision, actions)
        }
    }
}
