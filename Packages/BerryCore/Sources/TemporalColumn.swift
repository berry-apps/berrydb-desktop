import BerryDriverKit
import Foundation

/// A column of days, of times or of both, and the one form in which its
/// values are sent.
///
/// How a server reads other forms depends on what the statement does not say.
/// SQL Server 2022 read `2024-03-04` into a `datetime` as 3 April under
/// `SET DATEFORMAT dmy`, PostgreSQL reads a `timestamptz` without an offset in
/// the time zone of the session, and MySQL without strict mode stores a zero
/// date for a text it does not understand. So a text is read here, written
/// anew as ISO 8601, and refused when it is in no form that is known here.
public struct TemporalColumn: Equatable, Sendable {
    public enum Clock: Equatable, Sendable {
        /// The column stores what the clock on the wall shows.
        case local
        /// The column stores a moment, shown in UTC.
        case moment
        /// MySQL's `TIMESTAMP`: a moment, shown in the time zone of the
        /// connection. Where the driver knows which one that is, the grid
        /// shows it in UTC (`shownInUTC`).
        case connection
        /// PostgreSQL's `timetz` and SQL Server's `datetimeoffset` store the
        /// offset, which is a part of the text.
        case offset
    }

    public let hasDay: Bool
    /// Nil for a column without a time.
    public private(set) var clock: Clock?
    /// What is kept of a second. The rest would be rounded, up to the next
    /// day.
    private enum Precision: Equatable {
        case digits(Int)
        /// SQL Server's `datetime`: .000, .003 or .007
        /// (https://learn.microsoft.com/en-us/sql/t-sql/data-types/datetime-transact-sql).
        case ticks
        /// SQL Server's `smalldatetime`, which has no seconds.
        case minutes
    }

    private let precision: Precision
    private let driver: DriverID

    init?(catalogType: String, driver: DriverID) {
        self.driver = driver
        let most: Int
        let name = ReadValueExactness.typeName(catalogType).trimmingCharacters(in: .whitespaces)
        switch (name, driver) {
        case ("date", _): (hasDay, clock, most) = (true, nil, 0)
        case ("time", .mysql): (hasDay, clock, most) = (false, .local, 0)
        case ("time", .sqlserver): (hasDay, clock, most) = (false, .local, 7)
        case ("time without time zone", .postgres): (hasDay, clock, most) = (false, .local, 6)
        case ("time with time zone", .postgres): (hasDay, clock, most) = (false, .offset, 6)
        case ("timestamp without time zone", .postgres): (hasDay, clock, most) = (true, .local, 6)
        case ("timestamp with time zone", .postgres): (hasDay, clock, most) = (true, .moment, 6)
        case ("datetime", .mysql): (hasDay, clock, most) = (true, .local, 0)
        case ("timestamp", .mysql): (hasDay, clock, most) = (true, .connection, 0)
        case ("datetime", .sqlserver): (hasDay, clock, most) = (true, .local, 3)
        case ("smalldatetime", .sqlserver): (hasDay, clock, most) = (true, .local, 0)
        case ("datetime2", .sqlserver): (hasDay, clock, most) = (true, .local, 7)
        case ("datetimeoffset", .sqlserver): (hasDay, clock, most) = (true, .offset, 7)
        default: return nil
        }
        precision = switch (name, driver) {
        case ("datetime", .sqlserver): .ticks
        case ("smalldatetime", .sqlserver): .minutes
        default: .digits(ReadValueExactness.typeNumbers(catalogType).first ?? most)
        }
    }

    /// A value in the form that is asked for.
    public var example: String {
        guard let clock else { return "2025-01-31" }
        let time = precision == .minutes ? "14:30" : "14:30:00"
        let zone = clock == .moment || clock == .offset ? "+07:00" : ""
        return (hasDay ? "2025-01-31 " : "") + time + zone
    }

    var takesWordsForDays: Bool { driver == .postgres && hasDay }

    /// The same column where the values that are shown are moments in UTC.
    var shownInUTC: TemporalColumn {
        var column = self
        if clock == .connection { column.clock = .moment }
        return column
    }

    /// A text of the grid as it is edited: without the `Z` of a moment, since
    /// a time without a zone is one in UTC there. A moment that is copied to a
    /// column without a zone keeps the time that was shown.
    func edited(_ text: String) -> String {
        clock != .offset && clock != .connection && text.hasSuffix("Z") ? String(text.dropLast()) : text
    }

    /// Day, time, AM or PM, zone and era. The time follows a space or a `T`.
    private static let form = try! NSRegularExpression(
        pattern: #"^(?:([0-9]{4,6})[-/]([0-9]{1,2})[-/]([0-9]{1,2}))?"#
            + #"(?:(?:^|T| +)(-)?([0-9]{1,3}):([0-9]{2})(?::([0-9]{2})(?:\.([0-9]+))?)?(?: ?([AP])M(?![A-Z]))?"#
            + #"(?: ?(Z|UTC|GMT|[A-Z_]+/[A-Z0-9_+/-]+|([+-])([0-9]{1,2})(?::?([0-9]{2})(?::([0-9]{2}))?)?))?)?( BC)?$"#,
        options: .caseInsensitive
    )

    /// `text` as it is sent. A time without an offset is one in UTC where the
    /// column has a time zone, which is what the note of the input says.
    ///
    /// `forComparison` takes more digits of a second than the column keeps,
    /// as in `<= 23:59:59.999` for the end of a day. MySQL and PostgreSQL
    /// compare with all of them, up to the six they know. SQL Server turns the
    /// text into the type of the column first, which rounds it up to the next
    /// day. It also takes a day that a `TIMESTAMP` of MySQL cannot store.
    func sent(_ text: String, forComparison: Bool = false) throws(CellInput.Refusal) -> String {
        let unread = CellInput.Refusal.notTemporal(example: example)
        let word = text.lowercased()
        if driver == .postgres, hasDay, ["infinity", "-infinity"].contains(word) || (word == "now" && clock == .moment) { return word }
        guard let match = Self.form.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { throw unread }
        let groups = (0..<match.numberOfRanges).map { group in Range(match.range(at: group), in: text).map { String(text[$0]) } }
        func number(_ group: Int) -> Int { groups[group].flatMap { Int($0) } ?? 0 }
        guard hasDay == (groups[1] != nil), hasDay || groups[5] != nil else { throw unread }

        let time = try clockText(groups, number, unread, forComparison: forComparison)
        var zone = try zoneText(groups, number, unread)
        var day = ""
        let isBC = groups[15] != nil
        if hasDay {
            let year = number(1)
            // MySQL stores this day unless its mode forbids it, and then says
            // so. Another day of the month or the year 0 would become it.
            let hasNoDate = year == 0 && number(2) == 0 && number(3) == 0
            let isZero = driver == .mysql && hasNoDate && time == "00:00:00" && groups[10] == nil
            // It is no moment.
            if isZero { zone = "" }
            let exists = BerryValue.daysSince1970(year: isBC ? 1 - year : year, month: number(2), day: number(3)) != nil
            guard isZero || (year > 0 && exists), driver == .postgres || (year <= 9999 && !isBC) else { throw unread }
            day = String(format: "%04d-%02d-%02d", year, number(2), number(3))
            // The range of a `TIMESTAMP` is one of UTC, and a day is left out
            // at either end since the time zone of the connection is not
            // known. A value outside of it can become a zero date
            // (https://dev.mysql.com/doc/refman/8.4/en/datetime.html).
            let first = "1970-01-02", last = "2038-01-18"
            let isTimestamp = driver == .mysql && (clock == .connection || clock == .moment)
            let isLater = day > last || (day == last && zone.hasPrefix("-"))
            if isTimestamp, !forComparison, !isZero, day < first || isLater { throw .outOfRange(first, last) }
        } else if isBC {
            throw unread
        }

        let era = isBC ? " BC" : ""
        // Midnight of a day is all that a column of days can take.
        guard clock != nil else {
            guard time == "00:00:00" else { throw unread }
            return day + era
        }
        return (hasDay ? day + "T" : "") + time + zone + era
    }

    private func clockText(
        _ groups: [String?], _ number: (Int) -> Int, _ unread: CellInput.Refusal, forComparison: Bool
    ) throws(CellInput.Refusal) -> String {
        var hour = number(5)
        let minute = number(6), second = number(7)
        var fraction = groups[8] ?? ""
        while fraction.last == "0" { fraction.removeLast() }
        if let half = groups[9]?.uppercased() {
            guard (1...12).contains(hour) else { throw unread }
            hour = hour % 12 + (half == "P" ? 12 : 0)
        }
        guard minute < 60, second < 60 else { throw unread }
        let isWholeHour = minute == 0 && second == 0 && fraction.isEmpty
        if driver == .mysql, !hasDay {
            // A longer one is cut to this without strict mode
            // (https://dev.mysql.com/doc/refman/8.4/en/time.html).
            let seconds = (hour * 60 + minute) * 60 + second
            let last = (838 * 60 + 59) * 60 + 59
            if seconds > last || (seconds == last && !fraction.isEmpty) { throw .outOfRange("-838:59:59", "838:59:59") }
        } else {
            // PostgreSQL has a 24:00 of its own, the end of the day.
            let isEndOfDay = driver == .postgres && !hasDay && hour == 24 && isWholeHour
            guard groups[4] == nil, hour < 24 || isEndOfDay else { throw unread }
        }
        switch precision {
        case .digits(let digits):
            let most = forComparison && driver != .sqlserver ? 6 : digits
            if fraction.count > most { throw .tooPrecise(most) }
        case .ticks:
            if fraction.count > 3 { throw .betweenTicks }
            if fraction.count == 3, !fraction.hasSuffix("3"), !fraction.hasSuffix("7") { throw .betweenTicks }
        case .minutes: if second > 0 || !fraction.isEmpty { throw .tooPreciseForMinutes }
        }
        let whole = String(format: "%@%02d:%02d:%02d", groups[4] ?? "", hour, minute, second)
        return fraction.isEmpty ? whole : whole + "." + fraction
    }

    private func zoneText(
        _ groups: [String?], _ number: (Int) -> Int, _ unread: CellInput.Refusal
    ) throws(CellInput.Refusal) -> String {
        if clock == .local || clock == nil {
            // PostgreSQL drops a zone here without a word, and MySQL turns
            // the time into one of the connection's time zone.
            guard groups[10] == nil else { throw unread }
            return ""
        }
        if clock == .connection, groups[10] == nil { return "" }
        let zone = groups[10] ?? "Z"
        if ["Z", "UTC", "GMT"].contains(zone.uppercased()) { return "+00:00" }
        guard let sign = groups[11] else {
            // The offset of a region depends on the day, and only PostgreSQL
            // reads its name.
            guard clock == .moment, driver == .postgres else { throw unread }
            return " " + zone
        }
        let hour = number(12), minute = number(13), second = number(14)
        guard hour < 16, minute < 60, second < 60, second == 0 || driver == .postgres else { throw unread }
        let offset = String(format: "%@%02d:%02d", sign, hour, minute)
        return second == 0 ? offset : offset + String(format: ":%02d", second)
    }
}
