import Foundation
import YeetCore

/// The age label of a rail row, formatted as the Rust home view formats it: seconds under a minute, then minutes, hours
/// and days with "ago". A week or more, or an update in the future, shows the UTC date.
enum RelativeAge {
    static func label(for updatedAt: SessionTimestamp, now: Date) -> String {
        let updated = Date(
            timeIntervalSince1970: Double(updatedAt.unixSeconds) + Double(updatedAt.nanoseconds) / 1_000_000_000)
        let seconds = Int(now.timeIntervalSince(updated).rounded(.towardZero))
        if seconds < 0 { return dateLabel(updated) }
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        if days < 7 { return "\(days)d ago" }
        return dateLabel(updated)
    }

    private static func dateLabel(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }
}
