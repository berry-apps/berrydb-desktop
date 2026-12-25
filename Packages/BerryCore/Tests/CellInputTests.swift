import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Cell input")
struct CellInputTests {
    @Test(arguments: [
        ("boolean", .postgres, .boolean), ("bit", .sqlserver, .boolean), ("bit(1)", .postgres, .text), ("bit(1)", .mysql, .text),
        ("date", .postgres, .date), ("date", .mysql, .date), ("time(3) without time zone", .postgres, .time), ("time(6)", .mysql, .time),
        ("timestamp(3) without time zone", .postgres, .timestamp(.local)), ("timestamp with time zone", .postgres, .timestamp(.moment)),
        ("datetime(6)", .mysql, .timestamp(.local)), ("timestamp(6)", .mysql, .timestamp(.connection)),
        ("datetime", .sqlserver, .timestamp(.local)), ("datetimeoffset", .sqlserver, .timestamp(.offset)), ("timestamp", .sqlserver, .text),
        ("enum('b','a','it''s','x,y','')", .mysql, .choice(["b", "a", "it's", "x,y", ""])), ("set('a','b')", .mysql, .text),
        ("character varying(20)", .postgres, .text), ("text", .postgres, .text), ("date[]", .postgres, .text), ("integer[]", .postgres, .text),
        ("mood", .postgres, .text), ("interval", .postgres, .text), ("boolean", .sqlite, .text), ("date", .libsql, .text), ("INTEGER", .sqlite, .text),
    ] as [(String, DriverID, CellInput)])
    func followsTheColumn(type: String, driver: DriverID, expected: CellInput) {
        #expect(CellInput(catalogType: type, driver: driver) == expected)
    }

    @Test func anUnknownColumnIsText() {
        #expect(CellInput(catalogType: nil, driver: .postgres) == .text)
        #expect(CellInput(catalogType: "boolean", driver: nil) == .text)
        #expect(CellInput(catalogType: "public.mood", driver: .postgres, values: ["sad", "ok"]) == .choice(["sad", "ok"]))
    }

    // MARK: Numbers

    @Test(arguments: [
        ("smallint", .postgres, ["-32768", "32767", "+5", "007"], ["-32769", "32768", "1.5", "1e2", "", "x"]),
        ("integer", .postgres, ["2147483647"], ["2147483648", "NaN"]),
        ("bigint", .postgres, ["-9223372036854775808", "9223372036854775807"], ["9223372036854775808", "1e400"]),
        ("bigint(20) unsigned", .mysql, ["18446744073709551615", "0"], ["18446744073709551616", "-1"]),
        ("tinyint(1)", .mysql, ["-128", "5"], ["128"]), ("tinyint", .sqlserver, ["255"], ["-1", "256"]),
        ("mediumint", .mysql, ["8388607"], ["8388608"]), ("int(10) unsigned zerofill", .mysql, ["4294967295"], ["-1"]),
        ("numeric(5,2)", .postgres, ["999.99", "-999.994", "NaN", "1e2", "1e-300"], ["999.995", "1000", "1--", "abc"]),
        ("decimal(5,2) unsigned", .mysql, ["0", "1.239"], ["-1", "NaN"]), ("numeric(3,0)", .postgres, ["999.4"], ["999.5"]),
        ("numeric", .postgres, ["1e400", "Infinity", String(repeating: "9", count: 60)], ["x"]),
        ("real", .postgres, ["1e38", "-Infinity"], ["1e39"]), ("double precision", .postgres, ["1e308"], ["1e309"]),
        ("float", .mysql, ["1e38"], ["1e39"]), ("float", .sqlserver, ["1e308"], ["1e309", "NaN"]),
    ] as [(String, DriverID, [String], [String])])
    func numbersAreCheckedAgainstTheType(type: String, driver: DriverID, good: [String], bad: [String]) throws {
        let limit = try #require(NumberLimit(catalogType: type, driver: driver))
        for text in good { #expect(limit.refusal(of: text) == nil, "\(text) in \(type)") }
        for text in bad { #expect(limit.refusal(of: text) != nil, "\(text) in \(type)") }
    }

    @Test func aNumberOutsideNamesTheRange() {
        let limit = NumberLimit(catalogType: "smallint", driver: .postgres)
        #expect(limit?.refusal(of: "40000") == .outOfRange(-32768, 32767))
        #expect(limit?.refusal(of: "4.5") == .notWhole)
        #expect(NumberLimit(catalogType: "numeric(5,2)", driver: .postgres)?.refusal(of: "1000") == .outOfRange(-999.99, 999.99))
    }

    // MARK: Dates

    @Test func anotherDayKeepsTheTime() {
        func set(_ text: String) -> String { CellInput.setting(year: 2025, month: 1, day: 9, in: text) }
        #expect(set("2024-12-31T23:59:58.123456") == "2025-01-09T23:59:58.123456")
        #expect(set("2024-12-31 23:59:58.1234567 +07:00") == "2025-01-09 23:59:58.1234567 +07:00")
        #expect(set("2024-12-31") == "2025-01-09")
        #expect(set("") == "2025-01-09")
        #expect(set("infinity") == "2025-01-09")
    }

    @Test(arguments: ["infinity", "-infinity", "0000-00-00", "0000-00-00 00:00:00", "2024-00-10", "0044-03-15 BC", "2023-02-29", "24-1-1", "", "12024-01-01"])
    func aCalendarCannotShow(text: String) {
        #expect(CellInput.day(in: text) == nil)
        #expect(CellInput.timestamp(.moment).sent(text) == text && CellInput.timestamp(.local).edited(text) == text)
    }

    @Test func aMomentIsSentWithItsZone() {
        let shown = "2024-01-02T03:04:05.123Z"
        for clock in [CellInput.Clock.local, .connection, .moment] {
            #expect(CellInput.timestamp(clock).edited(shown) == "2024-01-02T03:04:05.123")
        }
        #expect(CellInput.timestamp(.local).sent(shown) == "2024-01-02T03:04:05.123")
        #expect(CellInput.timestamp(.moment).sent(shown) == "2024-01-02T03:04:05.123+00:00")
        #expect(CellInput.timestamp(.moment).sent("2024-01-02 03:04") == "2024-01-02 03:04+00:00")
        #expect(CellInput.timestamp(.moment).sent("2024-01-02") == "2024-01-02 00:00:00+00:00")
        for typed in ["2024-01-02 03:04+07", "2024-01-02 03:04 Asia/Bangkok", "now"] {
            #expect(CellInput.timestamp(.moment).sent(typed) == typed)
        }
        #expect(CellInput.text.sent(shown) == shown && CellInput.text.edited(shown) == shown)
    }
}
