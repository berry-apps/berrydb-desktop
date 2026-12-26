import BerryDriverKit

/// What is typed into, or pasted into, a column of one type, and what is sent
/// for it. The one table for the rules (without a server) and for the servers
/// (stored as it reads, whatever the session's settings are).
public struct EnteredValues: Sendable, CustomStringConvertible {
    public let driver: DriverID
    /// The type as `ColumnInput` gets it.
    public let type: String
    /// Whether the column is declared with a domain or an alias type over
    /// `type`.
    public let isAlias: Bool
    /// By the text that is entered.
    public let sent: [String: String]
    /// Texts the server reads in several ways, or would store as another
    /// value.
    public let refused: [String]
    /// The stored value as SQL, where it is not the text that was sent.
    public let stored: [String: String]

    init(
        _ driver: DriverID, _ type: String, isAlias: Bool = false, _ sent: [String: String], refused: [String] = [],
        stored: [String: String] = [:]
    ) {
        (self.driver, self.type, self.isAlias) = (driver, type, isAlias)
        (self.sent, self.refused, self.stored) = (sent, refused, stored)
    }

    public var description: String { "\(type)\(isAlias ? " behind a name" : "") on \(driver.rawValue)" }

    /// The type in a statement. How many digits `money` keeps is a setting.
    public var definition: String { type.hasPrefix("money(") ? "money" : type }

    public static func on(_ driver: DriverID) -> [EnteredValues] { all.filter { $0.driver == driver } }

    public static let all = postgres + mysql + sqlServer

    private static let postgres: [EnteredValues] = [
        .init(.postgres, "timestamp with time zone", [
            "2025-1-5 10:00": "2025-01-05T10:00:00+00:00", "2025-01-05 10:00 PM": "2025-01-05T22:00:00+00:00",
            "2024-01-02T03:04:05.123Z": "2024-01-02T03:04:05.123+00:00", "2024-01-02": "2024-01-02T00:00:00+00:00",
            "2024-01-02 03:04+07": "2024-01-02T03:04:00+07:00", "2024-01-02 03:04 UTC": "2024-01-02T03:04:00+00:00",
            "2024-01-02 03:04 Asia/Bangkok": "2024-01-02T03:04:00 Asia/Bangkok",
            "2025-01-05 10:00 America/New_York": "2025-01-05T10:00:00 America/New_York",
            "2025-01-05 10:00 PM America/Chicago": "2025-01-05T22:00:00 America/Chicago", "infinity": "infinity",
            "0044-03-15 10:00:00+00 BC": "0044-03-15T10:00:00+00:00 BC", "12024-01-02 10:00": "12024-01-02T10:00:00+00:00",
        ], refused: [
            "Jan 5 2025 10:00", "2025-01-05 10:00 EST", "2025-01-05 10:00 UTC+7", "5/1/2025 10:00", "tomorrow", "2025-01-05-07",
            "2024-01-02 10:00:00.1234567",
        ]),
        .init(.postgres, "timestamp without time zone", [
            "2024-03-04": "2024-03-04T00:00:00", "2024-03-04T05:06:07.123456": "2024-03-04T05:06:07.123456", "-infinity": "-infinity",
            "0044-03-15 10:00:00 BC": "0044-03-15T10:00:00 BC", "12024-01-01T00:00:00": "12024-01-01T00:00:00",
        ], refused: ["2024-03-04 10:00+07", "2024-03-04T10:00:00Z", "2024-03-04 10:00 UTC", "now", "2024-03-04 +07"]),
        .init(.postgres, "timestamp(3) without time zone", ["2025-01-05 10:00:00.1250": "2025-01-05T10:00:00.125"], refused: [
            "2024-12-31 23:59:59.9996",
        ]),
        .init(.postgres, "date", [
            "2024-03-04": "2024-03-04", " 2024/3/4 ": "2024-03-04", "2024-03-04T00:00:00.000": "2024-03-04", "infinity": "infinity",
            "0044-03-15 BC": "0044-03-15 BC", "12024-01-01": "12024-01-01",
        ], refused: [
            "3/4/2024", "04.03.2024", "24-03-04", "20240304", "today", "2024-02-30", "2024-03-04 10:00", "March 4, 2024", "0000-01-01",
        ]),
        .init(.postgres, "date", isAlias: true, ["2024-3-4": "2024-03-04"], refused: ["3/4/2024"]),
        .init(.postgres, "time without time zone", [
            "9:05": "09:05:00", "10:00:00.123400": "10:00:00.1234", "12:30 am": "00:30:00", "24:00": "24:00:00",
        ], refused: [
            "10", "1000", "25:00", "24:01", "10:60", "13:00 PM", "10:00+07", "10:00Z", "now", "2024-03-04 10:00", "-1:00",
        ]),
        .init(.postgres, "time(1) without time zone", ["10:00:00.5": "10:00:00.5"], refused: ["10:00:00.12"]),
        .init(.postgres, "time with time zone", [
            "10:00": "10:00:00+00:00", "10:00Z": "10:00:00+00:00", "10:00:00+07:06:40": "10:00:00+07:06:40", "10:00:00-3": "10:00:00-03:00",
            "12:00 PM +0530": "12:00:00+05:30",
        ], refused: ["10:00 Asia/Bangkok", "10:00 EST", "10:00+16"]),
        .init(.postgres, "boolean", ["TRUE": "true", "f": "false", "1": "true", "off": "false"], refused: ["maybe"]),
        .init(.postgres, "money(2)", ["1234.5": "1234.5", "-0.010": "-0.010"], refused: ["1,234.50", "$5", "1.239"]),
        .init(.postgres, "numeric", ["1e-9": "1e-9"], refused: ["x", "1,5"]),
        .init(.postgres, "numeric(5,2)", ["999.99": "999.99", "1e2": "1e2", "1.500": "1.500", "nan": "nan"], refused: [
            "1000", "1.239", "999.994", "1e-3", "1--", "1e-9223372036854775808", "1e-99999999999999999999999",
        ]),
        .init(.postgres, "numeric(5,2)", isAlias: true, ["-1.25": "-1.25"], refused: ["1.239", "1000"]),
        .init(.postgres, "numeric(3,0)", ["999.0": "999.0"], refused: ["999.4"]),
        .init(.postgres, "double precision", ["-Infinity": "-Infinity", "1.5": "1.5"], refused: ["1e309"]),
        .init(.postgres, "double precision[]", ["{1.5,2}": "{1.5,2}"]),
        .init(.postgres, "integer", isAlias: true, ["7": "7"], refused: ["1.5", "2147483648"]),
    ]

    private static let mysql: [EnteredValues] = [
        .init(.mysql, "date", ["2024-3-4": "2024-03-04", "0000-00-00": "0000-00-00"], refused: [
            "2024-00-10", "24-03-04", "2024-02-30", "infinity", "2024-03-04 BC", "12024-01-01",
        ], stored: ["0000-00-00": "0"]),
        .init(.mysql, "datetime", ["2024-03-04 10:00 PM": "2024-03-04T22:00:00"], refused: [
            "2024-03-04 10:00+07:00", "2024-03-04T10:00:00Z", "now", "20240304100000", "0000-00-00 10:00:00", "2024-12-31 23:59:59.6",
        ]),
        .init(.mysql, "datetime(3)", ["2024-03-04T10:00:00.120000": "2024-03-04T10:00:00.12"], refused: ["2024-03-04 10:00:00.1234"]),
        // Without a zone in that of the connection, 7 hours ahead.
        .init(.mysql, "timestamp", [
            "2024-03-04 10:00": "2024-03-04T10:00:00", "2025-01-05T10:00:00Z": "2025-01-05T10:00:00+00:00",
            "2025-01-05 01:00 +0900": "2025-01-05T01:00:00+09:00",
        ], refused: [
            "2025-01-05 10:00 Asia/Tokyo", "0000-00-00 00:00:00Z", "1970-01-01", "2038-01-19 03:14:08", "2038-01-18 23:00-05:00",
        ], stored: [
            "2024-03-04 10:00": "'2024-03-04 03:00:00'", "2025-01-05T10:00:00Z": "'2025-01-05 10:00:00'",
            "2025-01-05 01:00 +0900": "'2025-01-04 16:00:00'",
        ]),
        .init(.mysql, "time", ["11:12": "11:12:00", "-12:30": "-12:30:00", "838:59:59": "838:59:59"], refused: [
            "1112", "12", "1 10:00:00", "839:00:00", "-900:00", "10:00:00.6",
        ]),
        .init(.mysql, "time(1)", ["100:00:00.50": "100:00:00.5"], refused: ["838:59:59.5"]),
        .init(.mysql, "year", ["2024": "2024"], refused: ["24", "0"]),
        .init(.mysql, "decimal(5,2)", ["-1.25": "-1.25", "999.990": "999.990"], refused: ["1.239", "1000", "1,5"]),
        .init(.mysql, "decimal(65,30)", ["1.5": "1.5"], refused: [
            "1.1234567890123456789012345678901", "1" + String(repeating: "0", count: 35),
        ]),
        .init(.mysql, "float(5,2)", ["1.25": "1.25", "1.23": "1.23"], refused: ["1.239", "1000"], stored: ["1.23": "1.2300000190734863"]),
        .init(.mysql, "int unsigned", ["7": "7"], refused: ["-1", "7.5"]),
        // MySQL would take the second label.
        .init(.mysql, "enum('b','a','1')", ["a": "a", "1": "1"], refused: ["2", "c"]),
    ]

    private static let sqlServer: [EnteredValues] = [
        .init(.sqlserver, "datetime", [
            "2024-03-04": "2024-03-04T00:00:00", "2024-03-04 10:00": "2024-03-04T10:00:00",
            "2024-03-04T05:06:07.997": "2024-03-04T05:06:07.997", "2024-03-04 05:06:07.120": "2024-03-04T05:06:07.12",
        ], refused: [
            "4 March 2024", "03/04/2024", "2024-03-04 10:00+07:00", "2024-03-04T10:00:00Z", "10:00", "2024-12-31 23:59:59.999",
            "2024-12-31 23:59:59.998", "2024-03-04 10:00:00.1234",
        ]),
        .init(.sqlserver, "datetime", isAlias: true, ["2024-03-04": "2024-03-04T00:00:00"], refused: ["03/04/2024", "2024-12-31 23:59:59.999"]),
        .init(.sqlserver, "smalldatetime", ["2024-03-04": "2024-03-04T00:00:00", "2024-03-04T10:07:00.000": "2024-03-04T10:07:00"], refused: [
            "2024-03-04 10:00:45", "2024-12-31 23:59:30",
        ]),
        .init(.sqlserver, "date", ["2024-3-4": "2024-03-04"], refused: ["04/03/2024", "0"]),
        .init(.sqlserver, "datetime2(7)", ["2024-03-04 10:00:00.1234567": "2024-03-04T10:00:00.1234567"], refused: [
            "2024-03-04 10:00:00.12345678",
        ]),
        .init(.sqlserver, "datetime2(0)", ["2024-12-31 23:59:59": "2024-12-31T23:59:59"], refused: ["2024-12-31 23:59:59.6"]),
        .init(.sqlserver, "datetime2(0)", isAlias: true, ["2024-3-4 1:02": "2024-03-04T01:02:00"], refused: ["2024-12-31 23:59:59.6"]),
        .init(.sqlserver, "datetimeoffset(0)", [
            "2024-03-04": "2024-03-04T00:00:00+00:00", "2024-03-04 10:00:00 +07:00": "2024-03-04T10:00:00+07:00",
        ], refused: ["2024-03-04 10:00 Asia/Bangkok", "2024-03-04 10:00+07:06:40", "2024-12-31 23:59:59.6"]),
        .init(.sqlserver, "time(3)", ["9:05": "09:05:00", "10:00:00.125": "10:00:00.125"], refused: ["23:59:59.9996"]),
        .init(.sqlserver, "bit", ["yes": "true", "0": "false"], refused: ["maybe"]),
        .init(.sqlserver, "bit", isAlias: true, ["no": "false"], refused: ["maybe"]),
        .init(.sqlserver, "int", isAlias: true, ["7": "7"], refused: ["1.5"]),
        .init(.sqlserver, "decimal(5,2)", ["1.25": "1.25"], refused: ["1.239", "1000", "1,5"]),
        .init(.sqlserver, "numeric(18,0)", ["-5": "-5"], refused: ["1.5"]),
        .init(.sqlserver, "money", [" -922337203685477.5808 ": "-922337203685477.5808"], refused: ["1,5", "1.23456"]),
        .init(.sqlserver, "smallmoney", ["-2.5": "-2.5"], refused: ["214748.3648"]),
        .init(.sqlserver, "real", ["1e5": "1e5"], refused: ["1e39", "NaN"]),
    ]
}
