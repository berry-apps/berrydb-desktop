import BerryDriverKit
import Foundation
import NIOCore
import PostgresNIO
import Testing

@testable import BerryDriverPostgres

/// Cell decoding from the binary wire format, without a server.
@Suite("Postgres cell decoding (no live server needed)")
struct PostgresDecodeTests {
    private func dateCell(days: Int32) -> PostgresCell {
        var buffer = ByteBuffer()
        buffer.writeInteger(days)
        return PostgresCell(bytes: buffer, dataType: .date, format: .binary, columnName: "day", columnIndex: 0)
    }

    /// A `date` is sent as a signed count of days from 2000-01-01
    /// (https://www.postgresql.org/docs/current/datatype-datetime.html), on
    /// the proleptic Gregorian calendar the server uses for every date, so
    /// a date before 1582 is not shifted onto the Julian calendar.
    @Test(arguments: [
        (Int32(8825), 2024, 2, 29),
        (Int32(0), 2000, 1, 1),
        (Int32(-1), 1999, 12, 31),
        (Int32(-182_562), 1500, 3, 1),
        (Int32(-730_119), 1, 1, 1),
        (Int32(2_921_939), 9999, 12, 31),
    ])
    func dateColumnDecodesAsDate(days: Int32, year: Int, month: Int, day: Int) {
        let value = PostgresDriverConnection.berryValue(from: dateCell(days: days))
        #expect(value == .date(DateComponents(year: year, month: month, day: day)))
        #expect(value.displayString == String(format: "%04d-%02d-%02d", year, month, day))
    }

    /// `infinity` and `-infinity` are sent as the largest and smallest
    /// 32-bit values, and kept as the words the server reads back.
    @Test func infiniteDatesKeepTheirSpelling() {
        #expect(PostgresDriverConnection.berryValue(from: dateCell(days: .max)) == .text("infinity"))
        #expect(PostgresDriverConnection.berryValue(from: dateCell(days: .min)) == .text("-infinity"))
    }

    /// A `timestamp` still decodes as an instant without a time zone.
    @Test func timestampColumnStaysATimestamp() {
        var buffer = ByteBuffer()
        buffer.writeInteger(Int64(1_500_000))
        let cell = PostgresCell(bytes: buffer, dataType: .timestamp, format: .binary, columnName: "t", columnIndex: 0)
        let expected = Date(timeIntervalSince1970: 946_684_800 + 1.5)
        #expect(PostgresDriverConnection.berryValue(from: cell) == .timestamp(expected, hasTimezone: false))
    }
}
