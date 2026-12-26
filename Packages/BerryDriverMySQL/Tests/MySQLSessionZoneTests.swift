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

    /// Only a statement whose rows cannot be of another zone than the one that
    /// was read before.
    @Test func aStatementThatCanSetTheZoneHasNone() {
        for sql in ["SELECT * FROM t", "  with x as (select 1) select * from x", "TABLE t", "((SELECT 1))", "/* time_zone */ SELECT at FROM t", "-- a\n# b\nTABLE t",
                    "SELECT * FROM t WHERE at = CONVERT_TZ(TIMESTAMP'2024-03-04 03:00:00', '+00:00', @@SESSION.time_zone)"] {
            #expect(MySQLDriverConnection.keepsZone(sql), "\(sql)")
        }
        for sql in ["SET time_zone = '+07:00'", "CALL p()", "EXECUTE s", "/* a */ CALL p()", "-- a\nEXECUTE s", "", "/* a */", "SHOW TABLE STATUS",
                    "SELECT /*! at */ FROM t", "/*! CALL p() */", "SET STATEMENT time_zone = '+07:00' FOR SELECT at FROM t",
                    "SELECT /*+ set_var(time_zone = '+07:00') */ at FROM t", "/*M! SET STATEMENT time_zone = '+07:00' FOR */ SELECT at FROM t"] {
            #expect(!MySQLDriverConnection.keepsZone(sql), "\(sql)")
        }
        for sql in ["SET autocommit = 1, time_zone = '+07:00'", "set names utf8mb4, time_zone = 'UTC'", "CALL p()", "/* a */ SELECT 1"] {
            #expect(MySQLDriverConnection.mayChangeZone(sql), "\(sql)")
        }
        for sql in ["SELECT 1", "UPDATE t SET at = NOW()", "COMMIT", "SET NAMES utf8mb4", "SET autocommit = 0"] { #expect(!MySQLDriverConnection.mayChangeZone(sql), "\(sql)") }
    }
}
