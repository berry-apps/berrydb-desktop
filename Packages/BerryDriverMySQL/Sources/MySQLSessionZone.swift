import BerryDriverKit
import Foundation

/// The time zone of a session. The server sends a `TIMESTAMP` as the clock
/// shows it there, and does not say which zone that is
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html), so a driver that
/// does not know it cannot tell which moment the value is.
///
/// Only a zone with one offset is known here. The name of a region stands
/// for the rules in the tables of the server, which can be others than those
/// of this Mac, and in an hour that comes twice the text fits two moments.
struct MySQLSessionZone: Sendable {
    /// Seconds ahead of UTC.
    let offset: Int

    /// `session` is the `time_zone` of the session, and `system` the zone of
    /// the server that `SYSTEM` stands for, an abbreviation
    /// (https://dev.mysql.com/doc/refman/8.4/en/time-zone-support.html). Nil
    /// when they do not name one zone for certain.
    init?(session: String?, system: String?) {
        let name = (session?.uppercased() == "SYSTEM" ? system : session)?.uppercased() ?? ""
        if name == "UTC" || name == "ETC/UTC" {
            offset = 0
        } else if session?.uppercased() != "SYSTEM", let seconds = Self.offset(name) {
            offset = seconds
        } else {
            return nil
        }
    }

    /// The seconds of `+07:00` or `-3:30`.
    private static func offset(_ name: String) -> Int? {
        let parts = name.dropFirst().split(separator: ":")
        guard let sign = name.first, sign == "+" || sign == "-", parts.count == 2,
              let hours = Int(parts[0]), let minutes = Int(parts[1]), (0...14).contains(hours), (0...59).contains(minutes)
        else { return nil }
        let seconds = (hours * 60 + minutes) * 60
        return sign == "-" ? -seconds : seconds
    }

    /// The moment at which the clock shows `local`, a time decoded as if it
    /// was one in UTC.
    func moment(of local: Date) -> Date {
        // By way of the microseconds, so that one moment is the same `Date`
        // whichever zone it was read in.
        let seconds = local.timeIntervalSince1970
        let whole = seconds.rounded(.down)
        let microseconds = ((seconds - whole) * 1_000_000).rounded()
        return Date(timeIntervalSince1970: whole - Double(offset) + microseconds / 1_000_000)
    }
}

/// A time with a zone as MySQL and MariaDB take it.
enum MySQLMoment {
    /// `utc`, `yyyy-MM-dd HH:mm:ss` with or without a fraction, in the time
    /// zone of the session that runs the statement. MySQL reads an offset in a
    /// literal from 8.0.19 on
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-literals.html).
    /// `CONVERT_TZ` is in the versions before and in MariaDB as well
    /// (https://mariadb.com/kb/en/convert_tz/). It answers NULL for a zone the
    /// server does not know, which that of its own session cannot be.
    static func literal(utc: String) -> String {
        "CONVERT_TZ(TIMESTAMP'\(utc)', '+00:00', @@SESSION.time_zone)"
    }

    /// By how many seconds clocks went back since 1970: half an hour, one, two
    /// and three hours, and seven in `Antarctica/Vostok`. Read from all zones
    /// of the tz database (https://www.iana.org/time-zones).
    private static let shifts = [1_800, 3_600, 7_200, 10_800, 25_200]

    /// `UNIX_TIMESTAMP` takes one of the two moments for a time that comes
    /// twice, and the other one is a shift away and shows the same
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-functions.html#function_unix-timestamp).
    static func countOfSameTime(as literal: String) -> String {
        let others = shifts.flatMap { ["- \($0)", "+ \($0)"] }.map { "FROM_UNIXTIME(UNIX_TIMESTAMP(moment) \($0))" }
        return "(SELECT COUNT(*) FROM (SELECT CAST(\(literal) AS DATETIME(6)) AS moment) AS shown"
            + " WHERE moment IN (\(others.joined(separator: ", "))))"
    }

    private static let form = try! NSRegularExpression(
        pattern: "^([0-9]{4})-([0-9]{2})-([0-9]{2})[T ]([0-9]{2}):([0-9]{2})(?::([0-9]{2})(\\.[0-9]{1,6})?)?"
            + " ?(?:Z|([+-])([0-9]{2}):?([0-9]{2})?)$"
    )

    /// `text`, a time with `Z` or an offset, as the time in UTC. Nil for any
    /// other text, and for a time a `TIMESTAMP` does not hold.
    static func utc(_ text: String) -> String? {
        // From 1970-01-01 00:00:01 to 2038-01-19 03:14:07. MariaDB holds more
        // since 11.5, and before that CONVERT_TZ converts nothing later.
        guard let (seconds, fraction) = moment(text), (1...2_147_483_647).contains(seconds) else { return nil }
        return utc(seconds: seconds, fraction: fraction)
    }

    /// As `literal`, for a comparison with a `TIMESTAMP`. That takes a time no
    /// server stores as well, as in `< 2040-01-01`. Nil for a text without a
    /// zone.
    ///
    /// CONVERT_TZ leaves a time out of its range as it is, which would be hours
    /// off, so one before the first or after the last moment of any server
    /// (2106-02-07 06:28:15, https://mariadb.com/kb/en/timestamp/) is replaced
    /// by one that is so in every time zone. MariaDB before 11.5 and MySQL
    /// before 8.0.28 convert nothing after 2038 either, and hold nothing. There
    /// a time in the 14 hours after the last moment can count as one before it.
    static func comparedLiteral(_ text: String) -> String? {
        guard let (seconds, fraction) = moment(text) else { return nil }
        if seconds < 1 { return "TIMESTAMP'1969-12-30 00:00:00'" }
        if seconds > 4_294_967_295 { return "TIMESTAMP'9999-12-31 00:00:00'" }
        return literal(utc: utc(seconds: seconds, fraction: fraction))
    }

    /// The seconds since 1970 of a time with `Z` or an offset, and its
    /// fraction with the point.
    private static func moment(_ text: String) -> (seconds: Int, fraction: String)? {
        guard let match = form.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func part(_ group: Int) -> String? { Range(match.range(at: group), in: text).map { String(text[$0]) } }
        func number(_ group: Int) -> Int { part(group).flatMap { Int($0) } ?? 0 }
        let hour = number(4), minute = number(5), second = number(6)
        guard let days = BerryValue.daysSince1970(year: number(1), month: number(2), day: number(3)),
              hour < 24, minute < 60, second < 60, number(9) < 16, number(10) < 60
        else { return nil }
        let ahead = (number(9) * 60 + number(10)) * (part(8) == "-" ? -1 : 1)
        let minutes = days * 1_440 + hour * 60 + minute - ahead
        return (minutes * 60 + second, part(7) ?? "")
    }

    /// `seconds` are not below 0.
    private static func utc(seconds: Int, fraction: String) -> String {
        let day = BerryValue.day(since1970: seconds / 86_400), rest = seconds % 86_400
        let date = String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
        return date + String(format: " %02d:%02d:%02d", rest / 3_600, rest / 60 % 60, rest % 60) + fraction
    }
}
