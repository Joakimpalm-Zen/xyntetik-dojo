import Foundation

/// Calendar dates (YYYY-MM-DD, UTC) and intervals (30d, 8w, 3m) for wake dates and re-verification.
public enum WakeDate {
    /// When `verify_every` is not set.
    public static let defaultInterval = "30d"

    private static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private static func formatter() -> DateFormatter {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    /// A real date written YYYY-MM-DD (2026-13-40 is not one).
    public static func date(_ text: String) -> Date? {
        guard text.range(of: #"^[0-9]{4}-[0-9]{2}-[0-9]{2}$"#, options: .regularExpression) != nil,
              let date = formatter().date(from: text), formatter().string(from: date) == text else { return nil }
        return date
    }

    /// The days an interval spans: n d, n w (7 days) or n m (30 days); nil when it is not one.
    public static func days(_ interval: String) -> Int? {
        guard let unit = interval.last, let n = Int(interval.dropLast()), n > 0 else { return nil }
        switch unit {
        case "d": return n
        case "w": return n * 7
        case "m": return n * 30
        default: return nil
        }
    }

    public static func adding(days: Int, to text: String) -> String? {
        guard let start = date(text), let end = calendar.date(byAdding: .day, value: days, to: start) else { return nil }
        return formatter().string(from: end)
    }

    /// Whole days from `from` to `to` (negative when `to` is earlier).
    public static func daysBetween(_ from: String, _ to: String) -> Int? {
        guard let a = date(from), let b = date(to) else { return nil }
        return calendar.dateComponents([.day], from: a, to: b).day
    }
}

/// What `bocka due` lists: a hold whose wake date came, or a verification whose interval ran out.
public struct DueEntry: Equatable, Sendable {
    public enum Kind: String, Sendable { case wake = "came back", expired = "verification expired" }
    public let item: Item
    public let kind: Kind
    /// The wake date, or the date the verification expired.
    public let date: String
    public let daysOver: Int
}

extension Store {
    /// In plan order, the holds whose date has come and the verifications that have expired, as of
    /// `today`. Nothing is changed: a person or an agent decides.
    public func due(today: String, project: String? = nil) -> [DueEntry] {
        planOrder(project: project).flatMap { item -> [DueEntry] in
            var found: [DueEntry] = []
            if item.hold != nil, let until = item.holdUntil, let over = WakeDate.daysBetween(until, today), over >= 0 {
                found.append(DueEntry(item: item, kind: .wake, date: until, daysOver: over))
            }
            if item.status.isOpen, let verified = item.verified,
               let span = WakeDate.days(item.verifyEvery ?? WakeDate.defaultInterval),
               let expiry = WakeDate.adding(days: span, to: verified),
               let over = WakeDate.daysBetween(expiry, today), over > 0 {
                found.append(DueEntry(item: item, kind: .expired, date: expiry, daysOver: over))
            }
            return found
        }
    }

    /// Readiness with the calendar: a held item whose wake date has come says so in its reason.
    public func readiness(of item: Item, today: String) -> Readiness {
        var readiness = readiness(of: item)
        if readiness.state == .held, let holder = self.item(readiness.source ?? item.id), let until = holder.holdUntil,
           let over = WakeDate.daysBetween(until, today), over >= 0 {
            readiness.reason += "; wake date \(until) passed"
        }
        return readiness
    }
}
