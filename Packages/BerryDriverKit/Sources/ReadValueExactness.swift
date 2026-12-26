import Foundation

/// Whether a value a driver read is exact enough for a condition that finds
/// the row still holding it, for `SQLDialect.nullSafeEquals`. A condition on a
/// value that was rounded or altered on the way never matches, and would
/// report a change nobody made.
public enum ReadValueExactness {
    /// The value is written a second time into the statement, so a cell of
    /// many megabytes would double what the server has to accept.
    static let longestText = 1_000_000

    /// False for text that may not be what the server holds: U+FFFD stands
    /// for bytes that could not be decoded, and a NUL ends a SQLite literal
    /// (https://www.sqlite.org/nulinstr.html).
    public static func isExact(_ text: String) -> Bool {
        text.utf8.count <= longestText && !text.unicodeScalars.contains { $0 == "\u{FFFD}" || $0 == "\0" }
    }

    /// False where a `Date` cannot tell two neighbouring microseconds apart.
    /// It counts seconds from 2001 in a `Double`, and `SQLTimestampText` from
    /// 1970. Below 2^31 seconds those are spaced at most 2.4e-7 apart, so
    /// rounding twice stays under half a microsecond. Below 2^32 the spacing
    /// is 4.8e-7, enough to tell a whole second from one with a fraction.
    public static func isExact(_ date: Date) -> Bool {
        let seconds = date.timeIntervalSince1970
        let farthest = max(abs(seconds), abs(date.timeIntervalSinceReferenceDate))
        if farthest < 2_147_483_648 { return true }
        return farthest < 4_294_967_296 && seconds == seconds.rounded()
    }

    /// Whether two values that read the same are the same in the database.
    public static func isReadExactly(_ value: BerryValue) -> Bool {
        switch value {
        case .timestamp(let date, _): isExact(date)
        case .text(let text), .json(let text): !text.unicodeScalars.contains("\u{FFFD}")
        default: true
        }
    }

    /// Whether a literal of the value stores it again as it was read. That of
    /// -0 is read as 0.
    public static func canBeWrittenBack(_ value: BerryValue) -> Bool {
        guard isReadExactly(value) else { return false }
        return switch value {
        case .unknown: false
        case .double(let number): number != 0 || number.sign == .plus
        case .text(let text), .json(let text): !text.utf8.contains(0)
        default: true
        }
    }

    /// `catalogType` in lower case without its length or precision:
    /// `timestamp(3) without time zone` gives `timestamp without time zone`.
    public static func typeName(_ catalogType: String) -> String {
        let name = catalogType.lowercased()
        guard let open = name.firstIndex(of: "("), let close = name[open...].firstIndex(of: ")") else { return name }
        return String(name[..<open]).trimmingCharacters(in: .whitespaces) + name[name.index(after: close)...]
    }

    /// The numbers that `typeName` leaves out: `numeric(5,2)` gives 5 and 2.
    public static func typeNumbers(_ catalogType: String) -> [Int] {
        let inside = catalogType.split(separator: "(").dropFirst().first?.split(separator: ")").first ?? ""
        return inside.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }
}
