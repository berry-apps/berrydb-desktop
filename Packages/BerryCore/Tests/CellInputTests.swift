import BerryDriverKit
import Foundation
import Testing

@testable import BerryCore

@Suite("Cell input")
struct CellInputTests {
    private static let kinds: [(String, DriverID, String)] = [
        ("boolean", .postgres, "boolean"), ("bit", .sqlserver, "boolean"), ("bit(1)", .postgres, "text"), ("bit(1)", .mysql, "text"),
        ("date", .postgres, "2025-01-31"), ("date", .mysql, "2025-01-31"), ("time(3) without time zone", .postgres, "14:30:00"),
        ("time(6)", .mysql, "14:30:00"), ("time with time zone", .postgres, "14:30:00+07:00"),
        ("timestamp(3) without time zone", .postgres, "2025-01-31 14:30:00"),
        ("timestamp with time zone", .postgres, "2025-01-31 14:30:00+07:00"), ("datetime(6)", .mysql, "2025-01-31 14:30:00"),
        ("smalldatetime", .sqlserver, "2025-01-31 14:30"), ("datetimeoffset(7)", .sqlserver, "2025-01-31 14:30:00+07:00"),
        ("timestamp", .sqlserver, "text"), ("set('a','b')", .mysql, "text"), ("character varying(20)", .postgres, "text"),
        ("text", .postgres, "text"), ("date[]", .postgres, "text"), ("integer[]", .postgres, "text"), ("mood", .postgres, "text"),
        ("interval", .postgres, "text"), ("boolean", .sqlite, "text"), ("date", .libsql, "text"), ("INTEGER", .sqlite, "text"),
        ("money", .postgres, "number"), ("money", .sqlserver, "number"), ("year", .mysql, "number"), ("integer", .postgres, "number"),
    ]

    @Test(arguments: kinds)
    func followsTheColumn(type: String, driver: DriverID, expected: String) {
        let kind = switch CellInput(catalogType: type, driver: driver) {
        case .text: "text"
        case .boolean: "boolean"
        case .number: "number"
        case .temporal(let column): column.example
        case .choice: "choice"
        }
        #expect(kind == expected)
    }

    @Test func anUnknownColumnIsText() {
        #expect(CellInput(catalogType: nil, driver: .postgres) == .text)
        #expect(CellInput(catalogType: "boolean", driver: nil) == .text)
        #expect(CellInput(catalogType: "public.mood", driver: .postgres, values: ["sad", "ok"]) == .choice(["sad", "ok"]))
    }

    /// The type as `information_schema` writes it.
    @Test(arguments: [
        ("enum('b','a','it''s','x,y','')", ["b", "a", "it's", "x,y", ""]),
        (#"enum('a\\b','\n','\r\n','\0','\\''')"#, [#"a\b"#, "\n", "\r\n", "\0", #"\'"#]),
        ("enum('a'", nil), ("enum(a)", nil), (#"enum('a\')"#, nil),
    ] as [(String, [String]?)])
    func theValuesOfAnEnum(type: String, values: [String]?) {
        #expect(CellInput(catalogType: type, driver: .mysql) == values.map(CellInput.choice) ?? .text)
    }

    // MARK: What is sent

    private enum Sent: Equatable {
        case text(String), null, refused(CellInput.Refusal)
    }

    private func entered(_ text: String, _ type: String, _ driver: DriverID, isNullable: Bool = true, values: [String]? = nil) -> Sent {
        do {
            let input = ColumnInput(catalogType: type, driver: driver, values: values, isNullable: isNullable)
            return try input.entered(text).map(Sent.text) ?? .null
        } catch {
            return .refused(error)
        }
    }

    /// The forms a value is typed in, or copied from a grid, and the one that
    /// is sent for each. No server reads that one by the language or the date
    /// order of the login, the time zone of the session or the SQL mode.
    private static let forms: [(String, DriverID, [String: String])] = [
        ("date", .postgres, [
            "2024-03-04": "2024-03-04", " 2024/3/4 ": "2024-03-04", "2024-03-04T00:00:00.000Z": "2024-03-04", "infinity": "infinity",
            "0044-03-15 BC": "0044-03-15 BC", "12024-01-01": "12024-01-01",
        ]),
        ("date", .mysql, ["2024-3-4": "2024-03-04", "0000-00-00": "0000-00-00"]),
        ("date", .sqlserver, ["2024-3-4": "2024-03-04"]),
        ("time without time zone", .postgres, [
            "9:05": "09:05:00", "10:00:00.123400": "10:00:00.1234", "12:30 am": "00:30:00", "24:00": "24:00:00",
        ]),
        ("time with time zone", .postgres, [
            "10:00": "10:00:00+00:00", "10:00:00+07:06:40": "10:00:00+07:06:40", "10:00:00-3": "10:00:00-03:00",
            "12:00 PM +0530": "12:00:00+05:30",
        ]),
        ("time(1)", .mysql, ["11:12": "11:12:00", "-12:30": "-12:30:00", "838:59:59": "838:59:59", "100:00:00.50": "100:00:00.5"]),
        ("time(7)", .sqlserver, ["10:00": "10:00:00"]),
        ("timestamp without time zone", .postgres, [
            "2024-03-04": "2024-03-04T00:00:00", "2024-03-04T05:06:07.123Z": "2024-03-04T05:06:07.123", "-infinity": "-infinity",
            "0044-03-15 10:00:00 BC": "0044-03-15T10:00:00 BC", "12024-01-01T00:00:00Z": "12024-01-01T00:00:00",
        ]),
        ("timestamp with time zone", .postgres, [
            "2025-1-5 10:00": "2025-01-05T10:00:00+00:00", "2025-01-05 10:00 PM": "2025-01-05T22:00:00+00:00",
            "2024-01-02T03:04:05.123Z": "2024-01-02T03:04:05.123+00:00", "2024-01-02": "2024-01-02T00:00:00+00:00",
            "2024-01-02 03:04+07": "2024-01-02T03:04:00+07:00", "2024-01-02 03:04 UTC": "2024-01-02T03:04:00+00:00",
            "2024-01-02 03:04 Asia/Bangkok": "2024-01-02T03:04:00 Asia/Bangkok", "NOW": "now", "infinity": "infinity",
            "0044-03-15 10:00:00+00 BC": "0044-03-15T10:00:00+00:00 BC",
        ]),
        ("datetime(3)", .mysql, [
            "2024-03-04 10:00": "2024-03-04T10:00:00", "2024-03-04T10:00:00.120000Z": "2024-03-04T10:00:00.12",
        ]),
        ("timestamp", .mysql, ["2024-03-04 10:00": "2024-03-04T10:00:00", "0000-00-00 00:00:00": "0000-00-00T00:00:00"]),
        ("datetime", .sqlserver, [
            "2024-03-04": "2024-03-04T00:00:00", "2024-03-04 10:00": "2024-03-04T10:00:00",
            "2024-03-04T05:06:07.997Z": "2024-03-04T05:06:07.997",
        ]),
        ("smalldatetime", .sqlserver, ["2024-03-04": "2024-03-04T00:00:00", "2024-03-04T10:07:00.000Z": "2024-03-04T10:07:00"]),
        ("datetime2(7)", .sqlserver, ["2024-03-04 10:00:00.1234567": "2024-03-04T10:00:00.1234567"]),
        ("datetimeoffset(0)", .sqlserver, [
            "2024-03-04": "2024-03-04T00:00:00+00:00", "2024-03-04 10:00:00 +07:00": "2024-03-04T10:00:00+07:00",
        ]),
        ("boolean", .postgres, ["TRUE": "true", "f": "false", "1": "true", "off": "false"]),
        ("bit", .sqlserver, ["yes": "true", "0": "false", "5": "true"]),
        ("money", .postgres, ["1234.5": "1234.5"]), ("money", .sqlserver, [" -922337203685477.5808 ": "-922337203685477.5808"]),
        ("numeric", .postgres, ["nan": "nan"]), ("year", .mysql, ["2024": "2024"]), ("enum('a','1')", .mysql, ["1": "1"]),
        ("text", .postgres, [" 3/4/24 ": " 3/4/24 ", "": ""]), ("varchar(9)", .mysql, ["": ""]), ("enum('a','')", .mysql, ["": ""]),
        ("bytea", .postgres, ["": ""]), ("integer", .sqlite, ["": "", "x": "x"]), ("date", .sqlite, ["": "", "3/4/24": "3/4/24"]),
    ]

    @Test(arguments: forms)
    func isSentInOneForm(type: String, driver: DriverID, forms: [String: String]) {
        for (text, sent) in forms {
            #expect(entered(text, type, driver) == .text(sent), "\(text) in \(type)")
            // What was staged is shown, and can be edited again.
            #expect(entered(sent, type, driver) == .text(sent), "\(sent) in \(type)")
        }
    }

    /// Texts that servers read in more than one way, or as something else
    /// than they say.
    private static let unread: [(String, DriverID, [String])] = [
        ("date", .postgres, [
            "3/4/2024", "04.03.2024", "24-03-04", "20240304", "today", "2024-02-30", "2024-03-04 10:00", "March 4, 2024", "0000-01-01",
        ]),
        ("date", .mysql, ["2024-00-10", "24-03-04", "infinity", "2024-03-04 BC", "12024-01-01"]),
        ("date", .sqlserver, ["04/03/2024", "0"]),
        ("time without time zone", .postgres, [
            "10", "1000", "25:00", "24:01", "10:60", "13:00 PM", "10:00+07", "now", "2024-03-04 10:00", "-1:00",
        ]),
        ("time with time zone", .postgres, ["10:00 Asia/Bangkok", "10:00 EST", "10:00+16"]),
        ("time", .mysql, ["1112", "12", "1 10:00:00"]),
        ("timestamp without time zone", .postgres, ["2024-03-04 10:00+07", "now", "2024-03-04 +07"]),
        ("timestamp with time zone", .postgres, [
            "Jan 5 2025 10:00", "2025-01-05 10:00 EST", "2025-01-05 10:00 UTC+7", "5/1/2025 10:00", "tomorrow", "2025-01-05-07",
        ]),
        ("datetime", .mysql, ["2024-03-04 10:00+07:00", "now", "20240304100000", "0000-00-00 10:00:00"]),
        ("datetime", .sqlserver, ["4 March 2024", "03/04/2024", "2024-03-04 10:00+07:00", "10:00"]),
        ("smalldatetime", .sqlserver, ["2024-03-04 10:00:45"]),
        ("datetimeoffset(0)", .sqlserver, ["2024-03-04 10:00 Asia/Bangkok", "2024-03-04 10:00+07:06:40"]),
    ]

    @Test(arguments: unread)
    func whatIsReadInSeveralWaysIsRefused(type: String, driver: DriverID, texts: [String]) {
        guard case .temporal(let column) = CellInput(catalogType: type, driver: driver) else {
            Issue.record("\(type) is no time")
            return
        }
        let refused = Sent.refused(.notTemporal(example: column.example))
        for text in texts { #expect(entered(text, type, driver) == refused, "\(text) in \(type)") }
        #expect(entered(column.example, type, driver) != refused)
    }

    @Test func aValueTheServerWouldChangeIsRefused() {
        #expect(entered("2024-03-04 10:00:00.5", "datetime", .mysql) == .refused(.tooPrecise(0)))
        #expect(entered("2024-03-04 10:00:00.1234", "datetime", .sqlserver) == .refused(.tooPrecise(3)))
        #expect(entered("2024-03-04 10:00:00.1234567", "timestamp with time zone", .postgres) == .refused(.tooPrecise(6)))
        #expect(entered("10:00:00.12", "time(1) without time zone", .postgres) == .refused(.tooPrecise(1)))
        for text in ["839:00:00", "838:59:59.5", "-900:00"] {
            #expect(entered(text, "time(1)", .mysql) == .refused(.outOfRange("-838:59:59", "838:59:59")))
        }
        for text in ["1970-01-01", "2038-01-19 03:14:08"] {
            #expect(entered(text, "timestamp", .mysql) == .refused(.outOfRange("1970-01-02", "2038-01-18")))
        }
        #expect(entered("maybe", "boolean", .postgres) == .refused(.notBoolean))
        // MySQL would take the second label.
        #expect(entered("2", "enum('a','b')", .mysql) == .refused(.notListed))
        #expect(entered("OK", "mood", .postgres, values: ["ok"]) == .refused(.notListed))
        #expect(entered("1,5", "money", .sqlserver) == .refused(.noNumber))
    }

    /// SQL Server has 1900-01-01 and 0 for an empty text, and MySQL without
    /// strict mode a zero date.
    @Test(arguments: [
        ("date", .postgres), ("date", .mysql), ("date", .sqlserver), ("time without time zone", .postgres), ("time", .mysql),
        ("time(7)", .sqlserver), ("timestamp with time zone", .postgres), ("timestamp without time zone", .postgres),
        ("timestamp", .mysql), ("datetime", .mysql), ("datetime", .sqlserver), ("smalldatetime", .sqlserver),
        ("datetime2(7)", .sqlserver), ("datetimeoffset(7)", .sqlserver), ("integer", .postgres), ("decimal(5,2)", .mysql),
        ("money", .sqlserver), ("float", .sqlserver), ("year", .mysql), ("boolean", .postgres), ("bit", .sqlserver), ("bit(4)", .mysql),
        ("uuid", .postgres), ("uniqueidentifier", .sqlserver), ("json", .mysql), ("enum('a','b')", .mysql),
    ] as [(String, DriverID)])
    func anEmptiedValueIsNull(type: String, driver: DriverID) {
        #expect(entered("", type, driver) == .null)
        #expect(entered("", type, driver, isNullable: false) == .refused(.empty))
    }

    @Test func aServerKeepsJSONAsTextOrNot() {
        func isStoredAnew(_ type: String, _ driver: DriverID) -> Bool {
            ColumnInput(catalogType: type, driver: driver, isNullable: true).isJSONStoredAnew
        }
        #expect(isStoredAnew("jsonb", .postgres) && isStoredAnew("json", .mysql))
        #expect(!isStoredAnew("json", .postgres) && !isStoredAnew("text", .postgres) && !isStoredAnew("json", .sqlite))
    }

    // MARK: Numbers

    @Test(arguments: [
        ("smallint", .postgres, ["-32768", "32767", "+5", "007"], ["-32769", "32768", "1.5", "1.0", "0.0", "1e2", "", "x"]),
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
        ("double unsigned", .mysql, ["0", "-0", "1.5"], ["-1.5"]), ("float(5,2)", .mysql, ["999.99"], ["1000"]),
        ("smallmoney", .sqlserver, ["214748.3647", "-214748.3648"], ["214748.3648"]), ("year", .mysql, ["1901", "2155"], ["24", "0", "2156"]),
    ] as [(String, DriverID, [String], [String])])
    func numbersAreCheckedAgainstTheType(type: String, driver: DriverID, good: [String], bad: [String]) throws {
        let limit = try #require(NumberLimit(catalogType: type, driver: driver))
        for text in good { #expect(limit.refusal(of: text) == nil, "\(text) in \(type)") }
        for text in bad { #expect(limit.refusal(of: text) != nil, "\(text) in \(type)") }
    }

    @Test func aNumberOutsideNamesTheRange() {
        let limit = NumberLimit(catalogType: "smallint", driver: .postgres)
        #expect(limit?.refusal(of: "40000") == .outOfRange("-32768", "32767"))
        #expect(limit?.refusal(of: "4.5") == .notWhole)
        #expect(NumberLimit(catalogType: "numeric(5,2)", driver: .postgres)?.refusal(of: "1000") == .outOfRange("-999.99", "999.99"))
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

    @Test(arguments: [
        "infinity", "-infinity", "0000-00-00", "0000-00-00 00:00:00", "2024-00-10", "0044-03-15 BC", "2023-02-29", "24-1-1", "", "12024-01-01",
    ])
    func aCalendarCannotShow(text: String) {
        #expect(CellInput.day(in: text) == nil)
    }

    @Test func aTimeIsEditedWithoutTheMarkOfUTC() {
        let shown = "2024-01-02T03:04:05.123Z"
        let types: [(String, DriverID)] = [
            ("timestamp without time zone", .postgres), ("timestamp with time zone", .postgres), ("timestamp(3)", .mysql),
        ]
        for (type, driver) in types {
            #expect(CellInput(catalogType: type, driver: driver).edited(shown) == "2024-01-02T03:04:05.123")
        }
        #expect(CellInput(catalogType: "datetimeoffset", driver: .sqlserver).edited(shown) == shown && CellInput.text.edited(shown) == shown)
    }
}
