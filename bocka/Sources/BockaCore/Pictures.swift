import Foundation

/// Pictures in an item. The files live in `items/<PROJECT>/<ID>/`, a folder beside `<ID>.md`, so
/// the synced plan folder carries them. The item names each one by a line of its body, on a line of its
/// own: `![caption](<ID>/<file>)`. The loader skips every name in `items/<PROJECT>/` that does not end
/// in `.md`, in this build and in every older one, so a plan with pictures opens anywhere and needs no
/// new format; an older build shows the line as text. Nothing that loads the plan reads a picture.
public enum Pictures {
    /// The largest picture `bocka attach` takes. The plan folder is synced, and a screenshot of a whole
    /// page fits well under it once scaled.
    public static let maxBytes = 10 * 1024 * 1024
    /// Where `bocka detach` moves a picture, inside the item's folder: out of every view, back with undo.
    public static let removedFolder = "removed"

    /// One picture a body names.
    public struct Line: Equatable, Sendable {
        public var caption: String
        /// The ID whose folder holds the file, as the line writes it.
        public var owner: String
        public var file: String

        public init(caption: String, owner: String, file: String) {
            self.caption = caption
            self.owner = owner
            self.file = file
        }

        /// `<ID>/<file>`, as the line and the change log write it.
        public var path: String { "\(owner)/\(file)" }
        public var text: String { "![\(caption)](\(path))" }
    }

    public enum Kind: String, CaseIterable, Sendable {
        case png, jpg, gif, heic, webp
    }

    /// The line's picture, when the whole line (spaces around it aside) is `![caption](<ID>/<file>)`.
    public static func line(_ raw: some StringProtocol) -> Line? {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard text.hasPrefix("!["), text.hasSuffix(")"), let close = text.range(of: "](") else { return nil }
        let caption = String(text[text.index(text.startIndex, offsetBy: 2)..<close.lowerBound])
        let path = String(text[close.upperBound..<text.index(before: text.endIndex)])
        guard !caption.contains("]"), !caption.contains("\n") else { return nil }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, FileShape.isItemStem(String(parts[0])), isFileName(String(parts[1])) else { return nil }
        return Line(caption: caption, owner: String(parts[0]), file: String(parts[1]))
    }

    /// The pictures a body names, in order.
    public static func lines(in body: String) -> [Line] {
        // A picture line begins `![`. Most bodies have none, and are told so from their bytes: taking a
        // body apart line by line, character by character, is slow, and this is asked of every item a
        // command prints.
        var marked = false
        var previous: UInt8 = 0
        for byte in body.utf8 {
            if byte == 0x5B && previous == 0x21 { marked = true; break }
            previous = byte
        }
        guard marked else { return [] }
        return body.split(whereSeparator: \.isNewline).compactMap { line($0) }
    }

    /// A file name a line may name: no folder, no leading dot, no space or bracket.
    public static func isFileName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains(where: { "/()[] \t\n".contains($0) })
    }

    /// What a file is, from its first bytes; nil for anything that is not one of the five kinds.
    public static func kind(of bytes: [UInt8]) -> Kind? {
        func starts(_ prefix: [UInt8], at offset: Int = 0) -> Bool {
            bytes.count >= offset + prefix.count && Array(bytes[offset..<offset + prefix.count]) == prefix
        }
        if starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { return .png }
        if starts([0xFF, 0xD8, 0xFF]) { return .jpg }
        if starts(Array("GIF87a".utf8)) || starts(Array("GIF89a".utf8)) { return .gif }
        if starts(Array("RIFF".utf8)), starts(Array("WEBP".utf8), at: 8) { return .webp }
        if starts(Array("ftyp".utf8), at: 4) {
            let brands = ["heic", "heix", "hevc", "hevx", "mif1", "msf1"]
            if brands.contains(where: { starts(Array($0.utf8), at: 8) }) { return .heic }
        }
        return nil
    }

    /// The caption in a file name: a-z, 0-9 and single hyphens, at most 40 characters.
    public static func slug(_ caption: String) -> String {
        var out = ""
        for scalar in caption.lowercased().unicodeScalars {
            if ("a"..."z").contains(scalar) || ("0"..."9").contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else if !out.isEmpty, !out.hasSuffix("-") {
                out += "-"
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.count > 40 {
            out = String(out.prefix(40))
            while out.hasSuffix("-") { out.removeLast() }
        }
        return out.isEmpty ? "picture" : out
    }

    /// `<date>-<n>-<slug>.<ext>`, with n one past the highest the item's folder used that day, its
    /// removed pictures included, so a name is never used twice.
    public static func fileName(date: String, caption: String, kind: Kind, existing: [String]) -> String {
        let prefix = "\(date)-"
        let used = existing.compactMap { name -> Int? in
            guard name.hasPrefix(prefix) else { return nil }
            return Int(name.dropFirst(prefix.count).prefix { $0.isNumber })
        }
        return "\(prefix)\((used.max() ?? 0) + 1)-\(slug(caption)).\(kind.rawValue)"
    }

    /// The item's picture folder, relative to the store.
    public static func folder(id: String, project: String) -> String { "items/\(project)/\(id)" }

    /// The names in an item's folder and in its removed folder, for `fileName`.
    public static func usedNames(in dir: URL, folder: String) -> [String] {
        let fm = FileManager.default
        let here = dir.appendingPathComponent(folder)
        let names = (try? fm.contentsOfDirectory(atPath: here.path)) ?? []
        let removed = (try? fm.contentsOfDirectory(atPath: here.appendingPathComponent(removedFolder).path)) ?? []
        return names + removed
    }
}

extension Item {
    /// The pictures this item's body names, in order.
    public var pictures: [Pictures.Line] { Pictures.lines(in: body) }
}

extension Store {
    /// Where a picture line's file is, relative to the store: in the folder of the item the line names.
    public func picturePath(_ line: Pictures.Line) -> String? {
        guard let owner = item(line.owner) else { return nil }
        return "\(Pictures.folder(id: owner.id, project: owner.project))/\(line.file)"
    }
}

extension Pictures {
    /// The picture a change log entry attached to `id`, from its `image` and `image_caption` fields.
    public static func attached(by entry: LogEntry, id: String) -> Line? {
        guard entry.op == "attach" else { return nil }
        func value(_ field: String) -> String? {
            guard let change = entry.changes.first(where: { $0.id == id && $0.field == field }), case .text(let text)? = change.after else { return nil }
            return text
        }
        guard let path = value("image") else { return nil }
        return line("![\(value("image_caption") ?? "")](\(path))")
    }
}
