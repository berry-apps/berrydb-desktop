import BerryDriverKit
import Foundation
import Testing

@testable import BerryDriverMySQL

@Suite("MySQL time zone of a session")
struct MySQLSessionZoneTests {
    /// 2024-03-04 10:00:00, as the driver decodes it without a zone.
    private static let shown = Date(timeIntervalSince1970: 1_709_546_400.25)

    private func moment(_ session: String?, _ system: String? = nil) -> Date? {
        MySQLSessionZone(session: session, system: system)?.moment(of: Self.shown)
    }

    @Test func anOffsetAndUTCAreCertain() {
        #expect(moment("+07:00") == Self.shown.addingTimeInterval(-7 * 3_600))
        #expect(moment("-3:30", "UTC") == Self.shown.addingTimeInterval(3.5 * 3_600))
        for (session, system) in [("+00:00", nil), ("UTC", "CST"), ("SYSTEM", "UTC")] as [(String, String?)] {
            #expect(moment(session, system) == Self.shown, "\(session)")
        }
    }

    /// `CST` stands for several zones, and a server between the app and the
    /// database may know neither variable.
    @Test func whatNamesNoZoneForCertainIsNone() {
        for (session, system) in [("SYSTEM", "CST"), ("SYSTEM", "+07"), ("SYSTEM", nil), (nil, nil), ("", ""), ("+07", nil), ("+99:00", nil)]
            as [(String?, String?)] {
            #expect(moment(session, system) == nil, "\(session ?? "nil") \(system ?? "nil")")
        }
    }

    private static let newYork = TimeZone(identifier: "America/New_York")!

    @Test func aNameIsOnlyAGuess() {
        let hanoi = TimeZone(identifier: "Asia/Ho_Chi_Minh")!
        func guesses(_ session: String?, _ system: String?) -> [TimeZone] {
            MySQLSessionZone.guesses(session: session, system: system, here: hanoi)
        }
        #expect(guesses("America/New_York", "UTC") == [Self.newYork])
        #expect(guesses("SYSTEM", "+07").prefix(2) == [hanoi, TimeZone(secondsFromGMT: 7 * 3_600)!])
        #expect(guesses("SYSTEM", "EST").first == hanoi && guesses("SYSTEM", "EST").count == 2)
        #expect(guesses("no zone", "UTC").isEmpty && guesses(nil, "EST").isEmpty && guesses("SYSTEM", nil).isEmpty)
    }

    /// New York went from 01:59:59 to 03:00:00 on 2024-03-10, and the hour
    /// from 01:00 came twice on 2024-11-03.
    @Test func aProofAsksOnBothSidesOfAChange() {
        let proof = MySQLSessionZone(Self.newYork).proof()
        #expect(proof.sql.hasPrefix("SELECT CONCAT_WS(',',FROM_UNIXTIME(86400),"))
        #expect(proof.sql.contains("FROM_UNIXTIME(1710053999),FROM_UNIXTIME(1710054000),"))
        #expect(proof.answer.hasPrefix("1970-01-01 19:00:00,"))
        #expect(proof.answer.contains(",2024-03-10 01:59:59,2024-03-10 03:00:00,"))
        #expect(proof.answer.contains(",2024-11-03 01:59:59,2024-11-03 01:00:00,"))
        // The same offset today, and another one in summer.
        #expect(MySQLSessionZone(TimeZone(secondsFromGMT: -5 * 3_600)!).proof().answer != proof.answer)
    }

    @Test func anHourThatCameTwiceIsNoMoment() {
        let zone = MySQLSessionZone(Self.newYork)
        func moment(_ hour: Double) -> Date? {
            // From midnight of 2024-11-03.
            zone.moment(of: Date(timeIntervalSince1970: 1_730_592_000 + hour * 3_600))
        }
        #expect(moment(0.5) == Date(timeIntervalSince1970: 1_730_592_000 + 4.5 * 3_600))
        #expect(moment(1.5) == nil)
        #expect(moment(2.5) == Date(timeIntervalSince1970: 1_730_592_000 + 7.5 * 3_600))
    }

    /// Only a statement whose rows cannot be of another zone than the one that
    /// was read before.
    @Test func aStatementThatCanSetTheZoneHasNone() {
        for sql in ["SELECT * FROM t", "  with x as (select 1) select * from x", "TABLE t", "(SELECT 1)", "/* a */ SELECT at FROM t",
                    "SELECT * FROM t WHERE at = CONVERT_TZ(TIMESTAMP'2024-03-04 03:00:00', '+00:00', @@SESSION.time_zone)"] {
            #expect(MySQLDriverConnection.keepsZone(sql), "\(sql)")
        }
        for sql in ["SET time_zone = '+07:00'", "CALL p()", "EXECUTE s", "SET STATEMENT time_zone = '+07:00' FOR SELECT at FROM t",
                    "SELECT /*+ set_var(time_zone = '+07:00') */ at FROM t", "/*M! SET STATEMENT time_zone = '+07:00' FOR */ SELECT at FROM t"] {
            #expect(!MySQLDriverConnection.keepsZone(sql), "\(sql)")
        }
        for sql in ["SET autocommit = 1, time_zone = '+07:00'", "set names utf8mb4, time_zone = 'UTC'", "CALL p()", "/* a */ SELECT 1"] {
            #expect(MySQLDriverConnection.mayChangeZone(sql), "\(sql)")
        }
        for sql in ["SELECT 1", "UPDATE t SET at = NOW()", "COMMIT"] { #expect(!MySQLDriverConnection.mayChangeZone(sql), "\(sql)") }
    }
}
