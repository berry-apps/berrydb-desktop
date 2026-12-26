import BerryDriverKit
import Foundation

/// The time zone of a session. The server sends a `TIMESTAMP` as the clock
/// shows it there, and does not say which zone that is
/// (https://dev.mysql.com/doc/refman/8.4/en/datetime.html), so a driver that
/// does not know it cannot tell which moment the value is.
struct MySQLSessionZone: Sendable {
    let zone: TimeZone

    init(_ zone: TimeZone) { self.zone = zone }

    /// `session` is the `time_zone` of the session, and `system` the zone of
    /// the server that `SYSTEM` stands for, an abbreviation
    /// (https://dev.mysql.com/doc/refman/8.4/en/time-zone-support.html). Nil
    /// when they do not name one zone for certain.
    init?(session: String?, system: String?) {
        let name = (session?.uppercased() == "SYSTEM" ? system : session)?.uppercased() ?? ""
        if name == "UTC" || name == "ETC/UTC" {
            zone = .gmt
        } else if session?.uppercased() != "SYSTEM", let seconds = Self.offset(name), let fixed = TimeZone(secondsFromGMT: seconds) {
            zone = fixed
        } else {
            return nil
        }
    }

    /// Zones that these names may stand for, to be proven by `isProven`. The
    /// name of a region can have other rules in the tables of the server, and
    /// an abbreviation such as `CST` is that of several zones. A server often
    /// runs where the app does.
    static func guesses(session: String?, system: String?, here: TimeZone = .current) -> [TimeZone] {
        guard let session, !session.isEmpty else { return [] }
        guard session.uppercased() == "SYSTEM" else { return [TimeZone(identifier: session)].compactMap { $0 } }
        guard let system, !system.isEmpty else { return [] }
        // Zones without an abbreviation are named like `+07`.
        let fixed = offset(system + (system.contains(":") ? "" : ":00")).flatMap { TimeZone(secondsFromGMT: $0) }
        var found: [TimeZone] = []
        for zone in [here, fixed, TimeZone(abbreviation: system)] {
            if let zone, !found.contains(zone) { found.append(zone) }
        }
        return found
    }

    /// Seconds since 1970 that tell the zone from another one: both sides of
    /// each change of its clocks in the range of a `TIMESTAMP`, and a day in
    /// winter and in summer of each year for the changes of another zone.
    private var telling: [Int] {
        let first = 86_400, last = 2_147_400_000, week = 7 * 86_400
        var seconds: Set<Int> = [first, last]
        for year in 1971...2037 {
            for month in [1, 7] {
                if let days = BerryValue.daysSince1970(year: year, month: month, day: 1) { seconds.insert(days * 86_400) }
            }
        }
        for start in stride(from: first, to: last, by: week) {
            var before = start, after = min(start + week, last)
            guard offset(at: before) != offset(at: after) else { continue }
            while after - before > 1 {
                let middle = (before + after) / 2
                if offset(at: middle) == offset(at: before) { before = middle } else { after = middle }
            }
            seconds.formUnion([before, after])
        }
        return seconds.sorted()
    }

    private func offset(at second: Int) -> Int { zone.secondsFromGMT(for: Date(timeIntervalSince1970: Double(second))) }

    /// Asks a server what its clock shows at the moments that tell the zone,
    /// and what it answers in the column `times` when it is this one.
    /// `FROM_UNIXTIME` answers in the time zone of the session
    /// (https://dev.mysql.com/doc/refman/8.4/en/date-and-time-functions.html#function_from-unixtime).
    func proof() -> (sql: String, answer: String) {
        let seconds = telling
        let calls = seconds.map { "FROM_UNIXTIME(\($0))" }.joined(separator: ",")
        let times = seconds.map { second in
            let local = second + offset(at: second)
            let day = BerryValue.day(since1970: local / 86_400), rest = local % 86_400
            let date = String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
            return date + String(format: " %02d:%02d:%02d", rest / 3_600, rest / 60 % 60, rest % 60)
        }
        return ("SELECT CONCAT_WS(',',\(calls)) AS times", times.joined(separator: ","))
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
    /// was one in UTC. Nil for an hour that comes twice when the clocks go
    /// back, since the server sends the same text both times.
    func moment(of local: Date) -> Date? {
        // A day before and after, the offsets are those on both sides of a
        // change that is near.
        let near = [-86_400.0, 86_400.0].map { zone.secondsFromGMT(for: local.addingTimeInterval($0)) }
        let fitting = Set(near).filter { zone.secondsFromGMT(for: local.addingTimeInterval(-Double($0))) == $0 }
        guard fitting.count == 1, let offset = fitting.first else { return nil }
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

    private static let form = try! NSRegularExpression(
        pattern: "^([0-9]{4})-([0-9]{2})-([0-9]{2})[T ]([0-9]{2}):([0-9]{2})(?::([0-9]{2})(\\.[0-9]{1,6})?)?"
            + " ?(?:Z|([+-])([0-9]{2}):?([0-9]{2})?)$"
    )

    /// `text`, a time with `Z` or an offset, as the time in UTC. Nil for any
    /// other text, and for a time a `TIMESTAMP` does not hold.
    static func utc(_ text: String) -> String? {
        guard let match = form.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        func part(_ group: Int) -> String? { Range(match.range(at: group), in: text).map { String(text[$0]) } }
        func number(_ group: Int) -> Int { part(group).flatMap { Int($0) } ?? 0 }
        let hour = number(4), minute = number(5), second = number(6)
        guard let days = BerryValue.daysSince1970(year: number(1), month: number(2), day: number(3)),
              hour < 24, minute < 60, second < 60, number(9) < 16, number(10) < 60
        else { return nil }
        let ahead = (number(9) * 60 + number(10)) * (part(8) == "-" ? -1 : 1)
        let minutes = days * 1_440 + hour * 60 + minute - ahead
        // From 1970-01-01 00:00:01 to 2038-01-19 03:14:07. Out of that range
        // CONVERT_TZ converts nothing.
        let seconds = minutes * 60 + second
        guard (1...2_147_483_647).contains(seconds) else { return nil }
        let day = BerryValue.day(since1970: minutes / 1_440), rest = minutes % 1_440
        let date = String(format: "%04d-%02d-%02d", day.year, day.month, day.day)
        return date + String(format: " %02d:%02d:%02d", rest / 60, rest % 60, second) + (part(7) ?? "")
    }
}
