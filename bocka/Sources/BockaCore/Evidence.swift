import Foundation

/// The typed words that prove a done item done. A word is `kind:value` and, like every list word,
/// has no space, comma or bracket in it, so a test is named by its target or file, not a command line.
public enum Evidence {
    /// The kinds, as the refusal names them.
    public static let kinds = "pr:<n>, commit:<sha>, test:<target>, file:<path>, or none"
    /// The one word with no value: there is no proof to give, and the status note says why.
    public static let none = "none"

    /// Why the words are not usable evidence, or nil when they are.
    public static func problem(with words: [String]) -> String? {
        if words.isEmpty { return "no evidence given" }
        if words.contains(none) { return words.count == 1 ? nil : "evidence=none stands alone" }
        for word in words {
            guard let colon = word.firstIndex(of: ":") else { return "\(word) is not kind:value (\(kinds))" }
            let kind = String(word[..<colon]), value = String(word[word.index(after: colon)...])
            guard !value.isEmpty else { return "\(word) has no value" }
            let ok: Bool
            switch kind {
            case "pr": ok = matches(value, #"^([A-Za-z0-9._-]+#)?[0-9]+$"#)
            case "commit": ok = matches(value, #"^([A-Za-z0-9._-]+@)?[0-9a-f]{7,40}$"#)
            case "test", "file": ok = true
            default: return "\(kind) is not a kind of evidence (\(kinds))"
            }
            if !ok { return "\(word) is not a \(kind) (\(kind == "pr" ? "a number, or repo#number" : "7 to 40 hex, or repo@hex"))" }
        }
        return nil
    }

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}
