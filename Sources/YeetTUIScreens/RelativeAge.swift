import Foundation
import YeetCore

/// The age label of a rail row, formatted as the Rust home view formats it: seconds under a minute, then minutes, hours
/// and days with "ago". A week or more, or an update in the future, shows the UTC date.
enum RelativeAge {
    static func label(for updatedAt: SessionTimestamp, now: Date, compact: Bool = false) -> String {
        let updated = Date(
            timeIntervalSince1970: Double(updatedAt.unixSeconds) + Double(updatedAt.nanoseconds) / 1_000_000_000)
        let seconds = Int(now.timeIntervalSince(updated).rounded(.towardZero))
        if seconds < 0 { return dateLabel(updated, compact: compact) }
        if seconds < 60 { return "\(seconds)s" }
        let suffix = compact ? "" : " ago"
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m\(suffix)" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h\(suffix)" }
        let days = hours / 24
        if days < 7 { return "\(days)d\(suffix)" }
        return dateLabel(updated, compact: compact)
    }

    // Reuse the immutable configuration across rows and spinner frames.
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func dateLabel(_ date: Date, compact: Bool) -> String {
        let label = formatter.string(from: date)
        return compact ? String(label.suffix(5)) : label
    }
}
