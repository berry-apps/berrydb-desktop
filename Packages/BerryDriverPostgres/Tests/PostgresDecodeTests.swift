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
        (Int32(8825), DateComponents(year: 2024, month: 2, day: 29)),
        (Int32(0), DateComponents(year: 2000, month: 1, day: 1)),
        (Int32(-1), DateComponents(year: 1999, month: 12, day: 31)),
        (Int32(-182_562), DateComponents(year: 1500, month: 3, day: 1)),
        (Int32(-730_119), DateComponents(year: 1, month: 1, day: 1)),
        (Int32(2_921_939), DateComponents(year: 9999, month: 12, day: 31)),
    ])
    func dateColumnDecodesAsDate(_ value: (days: Int32, expected: DateComponents)) {
        let decoded = PostgresDriverConnection.berryValue(from: dateCell(days: value.days))
        #expect(decoded == .date(value.expected))
        let (year, month, day) = (value.expected.year ?? 0, value.expected.month ?? 0, value.expected.day ?? 0)
        #expect(decoded.displayString == String(format: "%04d-%02d-%02d", year, month, day))
    }

    /// The day before 0001-01-01 is 0001-12-31 BC; there is no year 0.
    @Test func dateBeforeYearOneKeepsTheServerSpelling() {
        #expect(PostgresDriverConnection.berryValue(from: dateCell(days: -730_120)) == .text("0001-12-31 BC"))
        #expect(PostgresDriverConnection.berryValue(from: dateCell(days: -746_117)) == .text("0044-03-15 BC"))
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

    /// The number of bits, then the bits from the left, the last byte filled
    /// up with zeros (`bit_send` in PostgreSQL's `src/backend/utils/adt/varbit.c`).
    @Test(arguments: [
        (Int32(4), [UInt8(0x50)], "0101"), (Int32(9), [0xFF, 0x80], "111111111"), (Int32(0), [], ""),
    ])
    func bitsDecodeAsTheirDigits(count: Int32, bytes: [UInt8], digits: String) {
        for type in [PostgresDataType.bit, .varbit] {
            var buffer = ByteBuffer()
            buffer.writeInteger(count)
            buffer.writeBytes(bytes)
            let cell = PostgresCell(bytes: buffer, dataType: type, format: .binary, columnName: "b", columnIndex: 0)
            #expect(PostgresDriverConnection.berryValue(from: cell) == .text(digits))
        }
    }
    private func value(_ type: PostgresDataType, _ write: (inout ByteBuffer) -> Void) -> BerryValue {
        var buffer = ByteBuffer()
        write(&buffer)
        let cell = PostgresCell(bytes: buffer, dataType: type, format: .binary, columnName: "v", columnIndex: 0)
        return PostgresDriverConnection.berryValue(from: cell)
    }

    /// One group of digits, at the point, without a fraction. The largest is
    /// 9999.
    @Test func aGroupOfMoreThanFourDigitsIsNoNumber() {
        func numeric(_ group: UInt16) -> BerryValue {
            value(.numeric) { buffer in
                for part: UInt16 in [1, 0, 0, 0, group] { buffer.writeInteger(part) }
            }
        }
        #expect(numeric(9999) == .decimal("9999"))
        for group: UInt16 in [10_000, .max] {
            guard case .unknown = numeric(group) else {
                Issue.record("a group of \(group) was read as a number")
                continue
            }
        }
    }

    @Test func anyZoneOfATimeIsWritten() {
        func time(west: Int32) -> BerryValue {
            value(.timetz) { buffer in
                buffer.writeInteger(Int64(0))
                buffer.writeInteger(west)
            }
        }
        #expect(time(west: -25_200) == .text("00:00:00+07:00"))
        #expect(time(west: .min) == .text("00:00:00+596523:14:08"))
    }
}
