import Foundation

/// The JSON a command prints, written by Bocka itself.
///
/// A command with `--json` can print every body of a plan, megabytes of text, and the library's
/// writer took most of such a command's time on Linux. This one writes the few kinds of value a
/// command's output is made of: objects, lists, text, whole numbers, true and false. Any other
/// value is handed to the library's writer, so nothing a command could print before is refused now.
///
/// What a caller reads is unchanged: the same values under the same keys, the keys of an object in
/// one fixed order (by their UTF-8 bytes), text escaped as the library escapes it, no spaces.
public enum JSONText {
    public static func data(_ value: Any) throws -> Data {
        var out: [UInt8] = []
        out.reserveCapacity(1 << 16)
        try write(value, to: &out)
        return Data(out)
    }

    private static let quote = UInt8(ascii: "\"")
    private static let backslash = UInt8(ascii: "\\")
    private static let hex = Array("0123456789abcdef".utf8)

    private static func write(_ value: Any, to out: inout [UInt8]) throws {
        // By the value's own type, exactly. A number that came from the library's own reader is the
        // library's kind of number, which can be a whole number, a fraction or a truth value: only
        // the library knows which, so it writes those.
        let type = type(of: value)
        if type == String.self {
            write(value as! String, to: &out)
        } else if type == Int.self {
            out.append(contentsOf: String(value as! Int).utf8)
        } else if type == Bool.self {
            out.append(contentsOf: (value as! Bool) ? "true".utf8 : "false".utf8)
        } else if let object = value as? [String: Any] {
            out.append(UInt8(ascii: "{"))
            var first = true
            for key in object.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                write(key, to: &out)
                out.append(UInt8(ascii: ":"))
                try write(object[key]!, to: &out)
            }
            out.append(UInt8(ascii: "}"))
        } else if let list = value as? [Any] {
            out.append(UInt8(ascii: "["))
            var first = true
            for element in list {
                if !first { out.append(UInt8(ascii: ",")) }
                first = false
                try write(element, to: &out)
            }
            out.append(UInt8(ascii: "]"))
        } else {
            // Asked first: for a value it cannot write, the library on macOS raises an exception that
            // Swift cannot catch and the program dies, where the one on Linux throws.
            guard JSONSerialization.isValidJSONObject([value]) else { throw StoreError("a value cannot be written as JSON: \(type)") }
            out.append(contentsOf: try JSONSerialization.data(withJSONObject: value,
                                                              options: [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]))
        }
    }

    /// Text between quotes. A quote, a backslash and the control characters are escaped, the common
    /// ones by their short names; everything else goes out as its own UTF-8 bytes, a slash too.
    private static func write(_ text: String, to out: inout [UInt8]) {
        out.append(quote)
        var text = text
        text.withUTF8 { bytes in
            var from = 0
            for at in 0..<bytes.count {
                let byte = bytes[at]
                guard byte < 0x20 || byte == quote || byte == backslash else { continue }
                // the run of plain bytes before this one, in one piece
                if at > from { out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[from..<at])) }
                from = at + 1
                out.append(backslash)
                switch byte {
                case quote, backslash: out.append(byte)
                case 0x08: out.append(UInt8(ascii: "b"))
                case 0x09: out.append(UInt8(ascii: "t"))
                case 0x0A: out.append(UInt8(ascii: "n"))
                case 0x0C: out.append(UInt8(ascii: "f"))
                case 0x0D: out.append(UInt8(ascii: "r"))
                default:
                    out.append(contentsOf: [UInt8(ascii: "u"), UInt8(ascii: "0"), UInt8(ascii: "0"), hex[Int(byte >> 4)], hex[Int(byte & 0x0F)]])
                }
            }
            if bytes.count > from { out.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[from..<bytes.count])) }
        }
        out.append(quote)
    }
}
