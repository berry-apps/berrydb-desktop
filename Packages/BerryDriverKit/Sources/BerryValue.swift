import Foundation

/// Intermediate type system
/// Principle: no lossy coercion. DECIMAL is kept verbatim; unfamiliar types
/// fall into `.unknown` with the type name instead of crashing or mis-rounding.
public enum BerryValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case decimal(String)
    case text(String)
    case bytes(Data)
    case date(DateComponents)
    /// A moment when `hasTimezone`. Otherwise what a clock on the wall shows,
    /// in the `Date` that a clock in UTC shows it at.
    case timestamp(Date, hasTimezone: Bool)
    case json(String)
    case uuid(UUID)
    case unknown(raw: Data, typeName: String)
}

extension BerryValue {
    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// The bytes of a binary value a grid shows.
    static let shownBytes = 64

    /// The value as a grid shows it: a binary value ends after
    /// `shownBytes`, and one of a type no driver decodes is only named. For
    /// text that is read back, by a program or by a person who saves it, use
    /// `fullText`. NULL returns nil so the UI can style it separately.
    public var displayString: String? {
        switch self {
        case .null:
            return nil
        case .bool(let b):
            return b ? "true" : "false"
        case .int(let i):
            return String(i)
        case .double(let d):
            return String(d)
        case .decimal(let s), .text(let s), .json(let s):
            return s
        case .bytes(let data):
            return BinaryText.text(data.prefix(Self.shownBytes))
                + (data.count > Self.shownBytes ? "… (\(data.count) bytes)" : "")
        case .date(let c):
            let y = c.year ?? 0, m = c.month ?? 0, d = c.day ?? 0
            return String(format: "%04d-%02d-%02d", y, m, d)
        case .timestamp(let date, let hasTimezone):
            let text = Self.timestampText(date)
            return hasTimezone || !text.hasSuffix("Z") ? text : String(text.dropLast())
        case .uuid(let u):
            return u.uuidString.lowercased()
        case .unknown(let raw, let typeName):
            return "<\(typeName): \(raw.count) bytes>"
        }
    }

    /// The whole value as text, nil for NULL. A value of a type no driver
    /// decodes is the bytes the server sent, as in the JSON export: they lose
    /// nothing, and cannot be taken for the value the way its name could.
    public var fullText: String? {
        guard let binary else { return displayString }
        return BinaryText.text(binary)
    }

    /// The size of the text or the bytes the value holds, 0 for one that is
    /// no larger than any other. For keeping count of what a read has taken.
    public var heldBytes: Int {
        switch self {
        case .decimal(let text), .text(let text), .json(let text): text.utf8.count
        case .bytes(let data), .unknown(let data, _): data.count
        case .null, .bool, .int, .double, .date, .timestamp, .uuid: 0
        }
    }

    /// The bytes behind a value that `fullText` writes in hexadecimal.
    public var binary: Data? {
        switch self {
        case .bytes(let data), .unknown(let data, _): data
        default: nil
        }
    }

    /// Whether `displayString` leaves out a part of the value.
    public var isShownShortened: Bool {
        switch self {
        case .bytes(let data): data.count > Self.shownBytes
        case .unknown: true
        default: false
        }
    }

    /// ISO 8601 in UTC with milliseconds, or microseconds where the value has
    /// them. `Date.ISO8601FormatStyle` cuts the fraction off after three
    /// digits instead of rounding it, and most decimal fractions are a little
    /// less as a `Double`: on macOS 27.3 it wrote 0.123 s of a time in 2024
    /// as `.122`. A `Date` after the year 2106 or before 1834 cannot tell
    /// microseconds apart, so its fraction is rounded to milliseconds.
    private static func timestampText(_ date: Date) -> String {
        let instant = date.timeIntervalSince1970
        guard instant.isFinite else { return date.formatted(wholeSecondFormat) }
        let step = abs(instant) < 4_294_967_296 ? 1.0 : 1000.0
        var second = instant.rounded(.down)
        var microseconds = ((instant - second) * 1_000_000 / step).rounded() * step
        if microseconds >= 1_000_000 {
            second += 1
            microseconds = 0
        }
        var text = Date(timeIntervalSince1970: second).formatted(wholeSecondFormat)
        guard text.hasSuffix("Z") else { return text }
        let count = Int(microseconds)
        let digits = count.isMultiple(of: 1000) ? 3 : 6
        let written = String(digits == 3 ? count / 1000 : count)
        text.removeLast()
        text += "."
        text += String(repeating: "0", count: digits - written.count)
        text += written
        text += "Z"
        return text
    }

    private static let wholeSecondFormat = Date.ISO8601FormatStyle()

    /// The days from 1 January 1970 to a day of the Gregorian calendar,
    /// counted without a time zone, or nil when the calendar has no such
    /// day. The arithmetic is the one of
    /// https://howardhinnant.github.io/date_algorithms.html#days_from_civil.
    public static func daysSince1970(year: Int, month: Int, day: Int) -> Int? {
        guard (1 ... 12).contains(month), day >= 1 else { return nil }
        let isLeap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        let lengths = [31, isLeap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
        guard day <= lengths[month - 1] else { return nil }
        let shifted = month <= 2 ? year - 1 : year
        let era = (shifted >= 0 ? shifted : shifted - 399) / 400
        let yearOfEra = shifted - era * 400
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        return era * 146_097 + dayOfEra - 719_468
    }

    /// The day `days` after 1 January 1970, the other way round, by
    /// https://howardhinnant.github.io/date_algorithms.html#civil_from_days.
    /// 1 BC is the year 0. Foundation's Gregorian calendar turns to the
    /// Julian one before 1582.
    public static func day(since1970 days: Int) -> (year: Int, month: Int, day: Int) {
        let shifted = days + 719_468
        let era = (shifted >= 0 ? shifted : shifted - 146_096) / 146_097
        let dayOfEra = shifted - era * 146_097
        let yearOfEra = (dayOfEra - dayOfEra / 1_460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
        let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
        let shiftedMonth = (5 * dayOfYear + 2) / 153
        let month = shiftedMonth < 10 ? shiftedMonth + 3 : shiftedMonth - 9
        return (yearOfEra + era * 400 + (month <= 2 ? 1 : 0), month, dayOfYear - (153 * shiftedMonth + 2) / 5 + 1)
    }

    /// Numeric value for charting (Visualize Result), or nil for anything
    /// that isn't actually a number. Never coerces text/dates/etc. (no lossy
    /// guessing), and DECIMAL parses best-effort since it's stored verbatim
    /// as a string.
    public var numericValue: Double? {
        switch self {
        case .int(let i): Double(i)
        case .double(let d): d
        case .decimal(let s): Double(s)
        default: nil
        }
    }
}
