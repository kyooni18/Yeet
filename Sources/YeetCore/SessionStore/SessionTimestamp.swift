import Foundation

/// A UTC instant with nanosecond precision, matching chrono's `DateTime<Utc>` as Yeet persists it.
///
/// Two text forms exist, as in Rust: `serdeText` (the `Z` suffix used in stored records) and `rfc3339Text`
/// (the `+00:00` suffix used in summaries). Both print the fraction with the fewest digits that are exact:
/// none, 3, 6, or 9.
public struct SessionTimestamp: Equatable, Comparable, Sendable {
    public let unixSeconds: Int64
    /// `0..<1_000_000_000`.
    public let nanoseconds: Int32

    public init(unixSeconds: Int64, nanoseconds: Int32) {
        precondition((0..<1_000_000_000).contains(nanoseconds), "nanoseconds out of range")
        self.unixSeconds = unixSeconds
        self.nanoseconds = nanoseconds
    }

    public init(date: Date) {
        let interval = date.timeIntervalSince1970
        let whole = interval.rounded(.down)
        let fraction = Int32(min(999_999_999, max(0, ((interval - whole) * 1_000_000_000).rounded(.down))))
        self.init(unixSeconds: Int64(whole), nanoseconds: fraction)
    }

    public static func now() -> SessionTimestamp {
        SessionTimestamp(date: Date())
    }

    /// Parses an RFC 3339 timestamp with a `Z` or `±HH:MM` offset. Leap seconds (`:60`) are rejected.
    public init?(rfc3339 text: String) {
        let bytes = Array(text.utf8)
        var cursor = 0

        func digits(_ count: Int) -> Int? {
            guard cursor + count <= bytes.count else { return nil }
            var value = 0
            for index in cursor..<(cursor + count) {
                let byte = bytes[index]
                guard (48...57).contains(byte) else { return nil }
                value = value * 10 + Int(byte - 48)
            }
            cursor += count
            return value
        }

        func accept(_ expected: Character) -> Bool {
            guard cursor < bytes.count, bytes[cursor] == expected.asciiValue else { return false }
            cursor += 1
            return true
        }

        guard let year = digits(4), accept("-"), let month = digits(2), accept("-"), let day = digits(2),
              accept("T") || accept("t"),
              let hour = digits(2), accept(":"), let minute = digits(2), accept(":"), let second = digits(2)
        else { return nil }
        guard (1...12).contains(month), (1...Self.daysInMonth(year: year, month: month)).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }

        var nanos = 0
        if accept(".") {
            var count = 0
            while cursor < bytes.count, (48...57).contains(bytes[cursor]) {
                if count < 9 {
                    nanos = nanos * 10 + Int(bytes[cursor] - 48)
                }
                count += 1
                cursor += 1
            }
            guard count > 0 else { return nil }
            // Digits past the ninth are truncated, as chrono does. Short fractions are scaled up to nanoseconds.
            for _ in 0..<max(0, 9 - min(count, 9)) {
                nanos *= 10
            }
        }

        var offsetSeconds = 0
        if accept("Z") || accept("z") {
            offsetSeconds = 0
        } else if cursor < bytes.count, bytes[cursor] == 43 || bytes[cursor] == 45 {
            let sign = bytes[cursor] == 45 ? -1 : 1
            cursor += 1
            guard let offsetHour = digits(2), accept(":"), let offsetMinute = digits(2),
                  (0...23).contains(offsetHour), (0...59).contains(offsetMinute)
            else { return nil }
            offsetSeconds = sign * (offsetHour * 3600 + offsetMinute * 60)
        } else {
            return nil
        }
        guard cursor == bytes.count else { return nil }

        let days = Self.daysFromCivil(year: Int64(year), month: Int64(month), day: Int64(day))
        let seconds = days * 86_400 + Int64(hour * 3600 + minute * 60 + second) - Int64(offsetSeconds)
        self.init(unixSeconds: seconds, nanoseconds: Int32(nanos))
    }

    /// `2026-11-26T12:34:56.123Z`: the record form used in the event log.
    public var serdeText: String { formatted(zone: "Z") }

    /// `2026-11-26T12:34:56.123+00:00`: the summary form.
    public var rfc3339Text: String { formatted(zone: "+00:00") }

    public static func < (lhs: SessionTimestamp, rhs: SessionTimestamp) -> Bool {
        (lhs.unixSeconds, lhs.nanoseconds) < (rhs.unixSeconds, rhs.nanoseconds)
    }

    private func formatted(zone: String) -> String {
        let days = Self.floorDivide(unixSeconds, 86_400)
        let secondOfDay = unixSeconds - days * 86_400
        let (year, month, day) = Self.civilFromDays(days)
        let clock = [secondOfDay / 3600, (secondOfDay % 3600) / 60, secondOfDay % 60]
        var text = Self.padded(year, 4) + "-" + Self.padded(month, 2) + "-" + Self.padded(day, 2) + "T"
        text += clock.map { Self.padded($0, 2) }.joined(separator: ":")
        return text + fractionText + zone
    }

    private var fractionText: String {
        let nanos = Int64(nanoseconds)
        if nanos == 0 { return "" }
        if nanos % 1_000_000 == 0 { return "." + Self.padded(nanos / 1_000_000, 3) }
        if nanos % 1_000 == 0 { return "." + Self.padded(nanos / 1_000, 6) }
        return "." + Self.padded(nanos, 9)
    }

    // Howard Hinnant's civil-calendar algorithms, exact for the proleptic Gregorian calendar.

    private static func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
        let y = month <= 2 ? year - 1 : year
        let era = floorDivide(y, 400)
        let yearOfEra = y - era * 400
        let monthIndex = month > 2 ? month - 3 : month + 9
        let dayOfYear = (153 * monthIndex + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    private static func civilFromDays(_ days: Int64) -> (Int64, Int64, Int64) {
        let z = days + 719_468
        let era = floorDivide(z, 146_097)
        let dayOfEra = z - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let monthIndex = (5 * dayOfYear + 2) / 153
        let day = dayOfYear - (153 * monthIndex + 2) / 5 + 1
        let month = monthIndex < 10 ? monthIndex + 3 : monthIndex - 9
        let year = yearOfEra + era * 400 + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }

    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 2: return (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 ? 29 : 28
        case 4, 6, 9, 11: return 30
        default: return 31
        }
    }

    private static func floorDivide(_ value: Int64, _ divisor: Int64) -> Int64 {
        let quotient = value / divisor
        return (value % divisor != 0 && (value < 0) != (divisor < 0)) ? quotient - 1 : quotient
    }

    private static func padded(_ value: Int64, _ width: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, width - digits.count)) + digits
    }
}
