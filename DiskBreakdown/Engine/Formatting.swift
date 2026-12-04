import Foundation

/// Sizes the way Finder counts them (1 GB = 1,000,000,000 bytes), with one decimal only below 10
/// ("4.9 GB", "142 GB"), so numbers stay short and easy to compare.
enum ByteFormat {
    private static let units = ["KB", "MB", "GB", "TB", "PB"]

    static func string(_ bytes: Int64) -> String {
        if bytes <= 0 { return "0 KB" }
        if bytes < 1_000 { return "\(bytes) bytes" }
        var value = Double(bytes) / 1_000
        var unit = 0
        while value >= 999.5 && unit < units.count - 1 {
            value /= 1_000
            unit += 1
        }
        let digits = value < 9.95 ? 1 : 0
        return value.formatted(.number.precision(.fractionLength(0...digits))) + " " + units[unit]
    }
}

/// "3 weeks ago" style conclusions for dates.
enum Ago {
    /// How long ago, in words: "today", "5 days", "3 weeks", "8 months", "2 years".
    static func span(since date: Date, now: Date = .now) -> String {
        let days = Int(now.timeIntervalSince(date) / 86_400)
        switch days {
        case ..<1: return "today"
        case 1: return "1 day"
        case ..<14: return "\(days) days"
        case ..<60: return "\(days / 7) weeks"
        case ..<365: return "\(days / 30) months"
        case ..<730: return "1 year"
        default: return "\(days / 365) years"
        }
    }

    /// A conclusion about a location: "untouched for 8 months" or "changed 3 days ago".
    static func usage(_ date: Date?, now: Date = .now) -> String? {
        guard let date else { return nil }
        let days = now.timeIntervalSince(date) / 86_400
        if days < 1 { return "changed today" }
        if days < 30 { return "changed \(span(since: date, now: now)) ago" }
        return "untouched for \(span(since: date, now: now))"
    }
}

/// When the low-space alert speaks: below 10% free, at most once a day.
enum LowSpacePolicy {
    static let freeThreshold = 0.10

    static func shouldAlert(freeShare: Double, lastAlert: Date?, now: Date) -> Bool {
        guard freeShare < freeThreshold else { return false }
        guard let lastAlert else { return true }
        return now.timeIntervalSince(lastAlert) >= 86_400
    }
}
