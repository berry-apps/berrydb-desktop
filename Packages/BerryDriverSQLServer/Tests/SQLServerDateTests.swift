import BerryDriverKit
import CFreeTDS
import Foundation
import Testing

@testable import BerryDriverSQLServer

/// `date`, `time`, `datetime2` and `datetimeoffset` from the parts FreeTDS
/// gives, without a server.
@Suite("SQL Server dates from their parts")
struct SQLServerDateTests {
    private static let types = [SYBMSDATE, SYBMSTIME, SYBMSDATETIME2, SYBMSDATETIMEOFFSET]
    /// The last 100 ns of a day.
    private static let lastTime: UInt64 = 863_999_999_999

    private static func decode(days: Int32, time: UInt64 = 0, offset: Int16 = 0, as type: Int) -> BerryValue? {
        var value = DBDATETIMEALL()
        value.date = days
        value.time = time
        value.offset = offset
        return SQLServerConnection.decodeDateTimeAll(value, type: type)
    }

    @Test func theFirstAndTheLastDayAreRead() {
        let first = DateComponents(year: 1, month: 1, day: 1), last = DateComponents(year: 9999, month: 12, day: 31)
        #expect(Self.decode(days: -693_595, as: SYBMSDATE) == .date(first))
        #expect(Self.decode(days: 2_958_463, as: SYBMSDATE) == .date(last))
        #expect(Self.decode(days: -693_595, as: SYBMSDATETIME2) == .text("0001-01-01T00:00:00"))
        let end = Self.decode(days: 2_958_463, time: Self.lastTime, as: SYBMSDATETIME2)
        #expect(end == .text("9999-12-31T23:59:59.9999999"))
        #expect(Self.decode(days: 0, as: SYBMSTIME) == .text("00:00:00"))
        #expect(Self.decode(days: 0, time: Self.lastTime, as: SYBMSTIME) == .text("23:59:59.9999999"))
    }

    /// Day and time are those of UTC, which can be a day outside the range.
    @Test func anOffsetReachesTheFirstAndTheLastDay() {
        let tenHours: UInt64 = 360_000_000_000
        let first = Self.decode(days: -693_596, time: tenHours, offset: 840, as: SYBMSDATETIMEOFFSET)
        #expect(first == .text("0001-01-01T00:00:00+14:00"))
        let last = Self.decode(days: 2_958_464, time: tenHours, offset: -840, as: SYBMSDATETIMEOFFSET)
        #expect(last == .text("9999-12-31T20:00:00-14:00"))
        #expect(Self.decode(days: -693_596, time: tenHours, as: SYBMSDATETIMEOFFSET) == nil)
    }

    @Test(arguments: types)
    func partsOutsideTheRangeAreNoValue(type: Int) {
        #expect(Self.decode(days: 0, time: Self.lastTime + 1, as: type) == nil)
        #expect(Self.decode(days: 0, time: .max, as: type) == nil)
        for days in [Int32.min, -693_596, 2_958_464, .max] { #expect(Self.decode(days: days, as: type) == nil) }
    }
}
